begin;
select no_plan();

-- 0624 (REQ-ASC-2519-REJECT-01) opened Production with exactly the Sandbox packs.
select is(atum.apple_products('production')->'products', atum.apple_products('sandbox')->'products',
  'production SKU list equals Sandbox');
select is(atum.apple_products('production')->'checkoutOpen', 'true'::jsonb, 'production checkout is open');
select lives_ok($$update atum_private.apple_checkout_settings set apple_checkout_enabled=true
  where environment='production'$$, 'production checkout pre-launch constraint is lifted');
select is((select count(*)::integer from atum_private.apple_products where environment='production' and enabled),2,
  'both production SKUs are enabled');

select is(count(*)::integer,21,'only service_role can execute the seven Apple endpoints')
from (values ('atum.apple_products(text)'), ('atum.apple_account_token(uuid,text)'),
  ('atum.apple_sandbox_eligible(uuid,uuid)'), ('atum.apple_purchase_context(uuid,text)'),
  ('atum.apple_record_transaction(text,uuid,jsonb,jsonb)'), ('atum.apple_record_transaction_v12(text,text,uuid,jsonb,jsonb)'),
  ('atum.apple_refund_transaction(text,text,uuid)')) f(signature)
cross join (values ('anon'),('authenticated'),('service_role')) r(role_name)
where has_function_privilege(role_name,signature,'EXECUTE') = (role_name='service_role');
select ok(not has_function_privilege('service_role','atum_private.apple_tombstone_account(uuid)','EXECUTE'),
  'tombstone seam is private');
select ok(not has_function_privilege('service_role','atum_private.operator_apple_sandbox_allowlist(uuid,text,text,boolean,bigint)','EXECUTE'),
  'allowlisting is operator only');
select ok(not has_table_privilege('service_role','atum_private.apple_transactions','SELECT,INSERT,UPDATE,DELETE'),
  'service role cannot access the private purchase table directly');

create function pg_temp.iap_owner(n integer) returns uuid language sql immutable as $$
  select ('56700000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid
$$;
insert into atum.principals(id,kind) select pg_temp.iap_owner(n),'human' from generate_series(1,5) n;
select atum_private.operator_apple_sandbox_allowlist(pg_temp.iap_owner(n),'test','forward-port fixture',true,100)
  from generate_series(1,4) n;
insert into atum_private.apple_account_tokens(environment,owner,app_account_token)
select 'sandbox',pg_temp.iap_owner(n),pg_temp.iap_owner(n) from generate_series(1,4) n;
insert into atum_private.apple_products(environment,product_id,pack_id,paid_micro_protons,bonus_micro_protons,enabled,catalog_version,enabled_from)
values ('sandbox','com.atum.mobile.protons.forward_port_test','forward_port_test',81,19,true,1,'epoch');

create function pg_temp.iap_facts(tx text,n integer) returns jsonb language sql as $$
  select jsonb_build_object('transactionId',tx,'originalTransactionId',tx,'environment','Sandbox',
    'type','Consumable','quantity',1,'appAccountToken',pg_temp.iap_owner(n),'storefront','USA',
    'productId','com.atum.mobile.protons.forward_port_test','purchaseDate',1800000000000)
$$;
create function pg_temp.iap_purchase(tx text,n integer) returns text language sql as $$
  select atum.apple_record_transaction_v12('production','sandbox',pg_temp.iap_owner(n),pg_temp.iap_facts(tx,n))->>'state'
$$;
create function pg_temp.iap_notice(tx text,n integer,notice integer,kind text,at_ms bigint,fields jsonb default '{}')
returns jsonb language sql as $$
  select atum.apple_record_transaction_v12('production','sandbox',null,
    pg_temp.iap_facts(tx,n)||fields||case when kind='REFUND' then jsonb_build_object('revocationDate',at_ms) else '{}'::jsonb end,
    jsonb_build_object('notificationUUID',pg_temp.iap_owner(notice+1000),'notificationType',kind,'signedDate',at_ms))
$$;
create function pg_temp.iap_available(n integer) returns bigint language sql as $$
  select (ledger._balances(pg_temp.iap_owner(n))->>'available')::bigint
$$;

select throws_ok($$select atum.apple_account_token(pg_temp.iap_owner(5),'sandbox')$$,
  'P0001','apple_environment_mismatch','a human outside the allowlist cannot obtain a Sandbox token');
-- The operator close switch still refuses token issuance (0624 left it open by default).
update atum_private.apple_checkout_settings set apple_checkout_enabled=false where environment='production';
select throws_ok($$select atum.apple_account_token(pg_temp.iap_owner(1),'production')$$,
  'P0001','apple_checkout_closed','a closed production checkout issues no production token');
update atum_private.apple_checkout_settings set apple_checkout_enabled=true where environment='production';
select is(pg_temp.iap_purchase('567001',1),'credited','Sandbox works on a production-configured server');
select is(pg_temp.iap_purchase('567001',1),'already_credited','app replay deduplicates the transaction');
select is(ledger._balances(pg_temp.iap_owner(1))->>'paid','0','Sandbox issues no paid value');
select is(ledger._balances(pg_temp.iap_owner(1))->>'promo','100','the entire Sandbox pack goes to promo');
select throws_ok($$select pg_temp.iap_purchase('567002',1)$$,
  'P0001','apple_sandbox_cap_exceeded','lifetime cap blocks the next transaction');

select pg_temp.iap_notice('567001',1,1,'REFUND',1800000100000,'{"revocationType":"REFUND_PRORATED","revocationPercentage":40000}');
select is(pg_temp.iap_available(1),60::bigint,'a verified 40 percent refund debits only 40 promo');
select is((select refund_revocation_type from atum_private.apple_transactions where transaction_id='567001'),
  'REFUND_PRORATED','type retained in the transaction');
select is((select refund_revocation_percentage from atum_private.apple_transactions where transaction_id='567001'),
  40000,'percentage retained in milliunits');
select ok((select evidence->'transaction'->>'revocationPercentage'='40000'
  and not (evidence->'transaction' ? 'appAccountToken') from atum_private.apple_notifications
  where notification_uuid=pg_temp.iap_owner(1001)),'notice retains the refund fact without the token');
select pg_temp.iap_notice('567001',1,2,'REFUND',1800000100000);
select is(pg_temp.iap_available(1),60::bigint,'a same-date legacy replay cannot promote a partial refund to full');
select pg_temp.iap_notice('567001',1,3,'REFUND_REVERSED',1800000200000);
select is(pg_temp.iap_available(1),100::bigint,'reversal restores only the actual refund amount');
select is((select credited_micro_protons from atum_private.apple_sandbox_usage where principal=pg_temp.iap_owner(1)),
  100::bigint,'refund and reversal never reset the lifetime cap');

select pg_temp.iap_notice('567003',2,4,'REFUND',1800000100000);
select is(pg_temp.iap_purchase('567003',2),'revoked','refund before first delivery blocks credit');
select pg_temp.iap_notice('567003',2,5,'REFUND_REVERSED',1800000200000);
select is((select state from atum_private.apple_transactions where transaction_id='567003'),'received',
  'a newer reversal reopens the never-credited purchase');
select is(pg_temp.iap_available(2),0::bigint,'reopening does not move ledger funds');
select pg_temp.iap_notice('567003',2,6,'REFUND',1800000100000);
select is(pg_temp.iap_purchase('567003',2),'credited','fresh verified purchase credits after reversal and stale refund replay');
select is(pg_temp.iap_purchase('567003',2),'already_credited','reopened purchase credits exactly once');
select is((select count(*) from atum_private.apple_refund_adjustments where transaction_id='567003'),0::bigint,
  'no refund or reinstatement ledger receipts are created for the never-credited cycle');

select pg_temp.iap_notice('567004',3,7,'REFUND_REVERSED',1800000200000);
select pg_temp.iap_notice('567004',3,8,'REFUND',1800000100000);
select is(pg_temp.iap_purchase('567004',3),'credited','reversal delivered first also allows the legitimate first credit');
select lives_ok($$select ledger.charge(pg_temp.iap_owner(3),80,'usage_model','iap-hermes-model','iap-hermes-model')$$,
  'Hermes usage_model still charges on a healthy wallet');
select lives_ok($$select ledger.charge(pg_temp.iap_owner(3),10,'usage_pet','iap-hermes-pet','iap-hermes-pet')$$,
  'Hermes usage_pet still charges on a healthy wallet');
select lives_ok($$select ledger.charge(pg_temp.iap_owner(3),10,'usage_embedding','iap-hermes-embedding','iap-hermes-embedding')$$,
  'Hermes usage_embedding still charges on a healthy wallet');
select pg_temp.iap_notice('567004',3,9,'REFUND',1800000300000);
select is(pg_temp.iap_available(3),(-100)::bigint,'a full refund after spend creates exactly the outstanding debt');
select throws_ok($$select ledger.charge(pg_temp.iap_owner(3),1,'usage_model','iap-hermes-debt','iap-hermes-debt')$$,
  'P0001','ledger_insufficient_protons','Hermes cannot spend through Apple refund debt');
select pg_temp.iap_notice('567004',3,10,'REFUND_REVERSED',1800000400000);
select is(pg_temp.iap_available(3),0::bigint,'reinstatement repays refund debt without restoring spent value');

select is(pg_temp.iap_purchase('567005',4),'credited','fixture purchase for signed transaction reconciliation');
select atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.iap_facts('567005',4)||
  '{"revocationDate":1800000100000,"revocationType":"REFUND_PRORATED","revocationPercentage":33333}');
select is(pg_temp.iap_available(4),67::bigint,'direct verified prorated refund rounds the adjusted leg down');
select is((select refund_revocation_percentage from atum_private.apple_transactions where transaction_id='567005'),
  33333,'direct reconciliation retains the percentage');
select pg_temp.iap_notice('567005',4,11,'REFUND_REVERSED',1800000200000);
select pg_temp.iap_notice('567005',4,12,'REFUND',1800000300000,'{"revocationType":"REFUND_PRORATED"}');
select is(pg_temp.iap_available(4),100::bigint,'missing percentage on a typed prorated refund never debits in full');
select pg_temp.iap_notice('567005',4,13,'REFUND_REVERSED',1800000400000);
select is(pg_temp.iap_available(4),100::bigint,'reversing a zero-leg refund has no ledger effect');

-- Review r1 refund-cycle cases. Owners 6-12 are fresh fixtures.
insert into atum.principals(id,kind) select pg_temp.iap_owner(n),'human' from generate_series(6,12) n;
select atum_private.operator_apple_sandbox_allowlist(pg_temp.iap_owner(n),'test','forward-port r1 fixture',true,100)
  from generate_series(6,12) n;
insert into atum_private.apple_account_tokens(environment,owner,app_account_token)
select 'sandbox',pg_temp.iap_owner(n),pg_temp.iap_owner(n) from generate_series(6,12) n;
create function pg_temp.iap_row(tx text) returns atum_private.apple_transactions language sql as $$
  select * from atum_private.apple_transactions where transaction_id=tx
$$;
create function pg_temp.iap_delivered(n integer) returns boolean language sql as $$
  select exists(select 1 from atum_private.apple_refund_deliveries where notification_uuid=pg_temp.iap_owner(n+1000))
$$;

-- An unknown revocation type debits nothing and is flagged; a later full refund
-- in the same open cycle is still delivered and debits the whole credit.
select is(pg_temp.iap_purchase('567006',6),'credited','r1 fixture: unknown-type purchase credits');
select pg_temp.iap_notice('567006',6,20,'REFUND',1800000100000,'{"revocationType":"REFUND_FUTURE_KIND"}');
select is(pg_temp.iap_available(6),100::bigint,'an unknown revocation type creates no automatic debit');
select is((pg_temp.iap_row('567006')).support_reason,'refund_reconciliation_required',
  'a no-debit refund on a credited purchase is flagged for reconciliation');
select pg_temp.iap_notice('567006',6,21,'REFUND',1800000200000,'{"revocationType":"REFUND_FULL"}');
select is(pg_temp.iap_available(6),0::bigint,'a later full refund after an unknown type debits the whole credit');
select ok(pg_temp.iap_delivered(20) and pg_temp.iap_delivered(21),'both refunds in the open cycle are recorded as delivered');
select ok((pg_temp.iap_row('567006')).state='revoked' and (pg_temp.iap_row('567006')).refund_revocation_type='REFUND_FULL'
  and (pg_temp.iap_row('567006')).support_reason='refund_reconciliation_required',
  'the later refund is visible on the purchase and stays flagged');

-- Zero percentage, then 40 percent, then full: each later refund debits only the
-- remaining share; one reversal returns the whole cycle.
select is(pg_temp.iap_purchase('567007',7),'credited','r1 fixture: prorated-upgrade purchase credits');
select pg_temp.iap_notice('567007',7,22,'REFUND',1800000100000,'{"revocationType":"REFUND_PRORATED","revocationPercentage":0}');
select is(pg_temp.iap_available(7),100::bigint,'a zero-percentage prorated refund creates no debit');
select is((pg_temp.iap_row('567007')).support_reason,'refund_reconciliation_required','the zero-percentage refund is flagged');
select pg_temp.iap_notice('567007',7,23,'REFUND',1800000200000,'{"revocationType":"REFUND_PRORATED","revocationPercentage":40000}');
select is(pg_temp.iap_available(7),60::bigint,'a later 40 percent refund in the open cycle debits 40');
select pg_temp.iap_notice('567007',7,24,'REFUND',1800000300000,'{"revocationType":"REFUND_FULL","revocationPercentage":100000}');
select is(pg_temp.iap_available(7),0::bigint,'a prorated refund upgraded to full debits only the remaining 60');
select is((select array_agg(l.amount order by a.ordinal) from atum_private.apple_refund_legs l
  join atum_private.apple_refund_adjustments a using(operation) where a.transaction_id='567007'),
  array[40,60]::bigint[],'the upgrade records a second refund adjustment for the remaining share');
select pg_temp.iap_notice('567007',7,25,'REFUND',1800000400000,'{"revocationType":"REFUND_PRORATED","revocationPercentage":50000}');
select is(pg_temp.iap_available(7),0::bigint,'a smaller later refund never re-credits automatically');
select ok(pg_temp.iap_delivered(25) and (pg_temp.iap_row('567007')).refund_revocation_percentage=50000,
  'the smaller later refund is recorded for reconciliation');
select pg_temp.iap_notice('567007',7,26,'REFUND_REVERSED',1800000500000);
select is(pg_temp.iap_available(7),100::bigint,'one reversal returns every refund leg of the open cycle');
select is((pg_temp.iap_row('567007')).state,'credited','the reversed purchase is credited again');
select ok(not exists(select 1 from atum_private.apple_refund_outstanding('sandbox','567007')),'no refund debit remains outstanding');

-- REFUND_PRORATED at 100 percent and REFUND_FULL below 100 percent conflict.
select is(pg_temp.iap_purchase('567010',10),'credited','r1 fixture: conflicting-facts purchase credits');
select atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.iap_facts('567010',10)||
  '{"revocationDate":1800000100000,"revocationType":"REFUND_FULL","revocationPercentage":50000}');
select is(pg_temp.iap_available(10),100::bigint,'REFUND_FULL below 100 percent refuses an automatic debit');
select ok((pg_temp.iap_row('567010')).state='revoked' and (pg_temp.iap_row('567010')).support_reason='refund_reconciliation_required'
  and (pg_temp.iap_row('567010')).refund_revocation_percentage=50000,'REFUND_FULL below 100 percent is recorded and flagged');
select is(pg_temp.iap_purchase('567011',11),'credited','r1 fixture: prorated-at-100 purchase credits');
select pg_temp.iap_notice('567011',11,27,'REFUND',1800000100000,'{"revocationType":"REFUND_PRORATED","revocationPercentage":100000}');
select is(pg_temp.iap_available(11),100::bigint,'REFUND_PRORATED at 100 percent refuses an automatic debit');
select pg_temp.iap_notice('567011',11,28,'REFUND',1800000200000);
select is(pg_temp.iap_available(11),0::bigint,'a later legacy full refund after a conflicting one debits the credit');

-- needs_support, refund, reversal: the reopened purchase is stamped for redelivery.
select is(atum.apple_record_transaction_v12('production','sandbox',pg_temp.iap_owner(8),
  pg_temp.iap_facts('567008',8)||'{"productId":"com.atum.mobile.protons.unknown_r1"}')->>'state',
  'needs_support','r1 fixture: unknown SKU needs support');
select pg_temp.iap_notice('567008',8,29,'REFUND',1800000100000);
select is((pg_temp.iap_row('567008')).state,'revoked','a refund revokes the needs_support purchase without a debit');
select pg_temp.iap_notice('567008',8,30,'REFUND_REVERSED',1800000200000);
select ok((pg_temp.iap_row('567008')).state='received'
  and (pg_temp.iap_row('567008')).support_reason='reversal_redelivery_required',
  'a reversal reopens the purchase stamped reversal_redelivery_required');
select is(pg_temp.iap_available(8),0::bigint,'the reopened purchase moves no ledger funds');
select ok(to_regprocedure('atum_private.account_deletion_blockers(uuid)') is null
  or atum_private.account_deletion_blockers(pg_temp.iap_owner(8)) ? 'purchase_reconciliation_pending',
  'a reopened purchase blocks account deletion as purchase_reconciliation_pending (0561)');
select pg_temp.iap_notice('567003',2,31,'REFUND',1800000300000);
select is((pg_temp.iap_row('567003')).support_reason,null::text,'a credited purchase refunded in full needs no reconciliation flag');

-- Prorated refund on a two-leg Production credit, then upgraded and reversed.
insert into atum_private.apple_products(environment,product_id,pack_id,paid_micro_protons,bonus_micro_protons,enabled,catalog_version,enabled_from)
values ('production','com.atum.mobile.protons.forward_port_test','forward_port_test',80,20,true,1,'epoch');
insert into atum_private.apple_account_tokens(environment,owner,app_account_token) values('production',pg_temp.iap_owner(9),pg_temp.iap_owner(909));
create function pg_temp.iap_production(tx text,fields jsonb) returns jsonb language sql as $$
  select atum.apple_record_transaction_v12('production','production',case when fields ? 'revocationDate' then null
    else pg_temp.iap_owner(9) end,pg_temp.iap_facts(tx,909)||'{"environment":"Production","storefront":"VNM"}'||fields)
$$;
select is(pg_temp.iap_production('567009','{}')->>'state','credited','r1 fixture: two-leg Production credit');
select ok((ledger._balances(pg_temp.iap_owner(9))->>'paid')='80' and (ledger._balances(pg_temp.iap_owner(9))->>'promo')='20',
  'Production credit has paid and bonus legs');
select pg_temp.iap_production('567009','{"revocationDate":1800000100000,"revocationType":"REFUND_PRORATED","revocationPercentage":25000}');
select is(pg_temp.iap_available(9),75::bigint,'a 25 percent Production refund debits 25');
select is((select array_agg(l.amount order by l.amount) from atum_private.apple_refund_legs l
  join atum_private.apple_refund_adjustments a using(operation) where a.transaction_id='567009'),
  array[5,20]::bigint[],'the prorated Production refund debits both original legs in proportion');
select pg_temp.iap_production('567009','{"revocationDate":1800000200000,"revocationType":"REFUND_FULL"}');
select ok(pg_temp.iap_available(9)=0 and (ledger._balances(pg_temp.iap_owner(9))->>'paid')='0'
  and (ledger._balances(pg_temp.iap_owner(9))->>'promo')='0','the full upgrade debits the remaining 60 paid and 15 bonus');
select pg_temp.iap_notice('567009',909,32,'REFUND_REVERSED',1800000300000);
select is(pg_temp.iap_available(9),0::bigint,'a Sandbox-environment notice cannot reverse a Production refund');
select atum.apple_record_transaction_v12('production','production',null,
  pg_temp.iap_facts('567009',909)||'{"environment":"Production"}',
  jsonb_build_object('notificationUUID',pg_temp.iap_owner(1033),'notificationType','REFUND_REVERSED','signedDate',1800000300000));
select ok(pg_temp.iap_available(9)=100 and (ledger._balances(pg_temp.iap_owner(9))->>'paid')='80',
  'the Production reversal restores both legs of the whole cycle');

-- The same verified chronology must produce the same balance for every delivery
-- order. Receipts are append-only, so intermediate effects can differ.
create temp table cycle_cases as
select 19+row_number() over (order by first_amount,delivery_order)::integer as owner,
  first_amount,second_amount,delivery_order,refund_legs,reinstate_legs
from (values
  (100,40,'123',array[100,40],array[100]),
  (100,40,'132',array[100,40],array[100]),
  (100,40,'213',array[40],array[]::integer[]),
  (100,40,'231',array[40],array[]::integer[]),
  (100,40,'312',array[40,60,40],array[100]),
  (100,40,'321',array[40],array[]::integer[]),
  (40,100,'123',array[40,100],array[40]),
  (40,100,'132',array[40,60,100],array[100]),
  (40,100,'213',array[100],array[]::integer[]),
  (40,100,'231',array[100],array[]::integer[]),
  (40,100,'312',array[100,100],array[100]),
  (40,100,'321',array[100],array[]::integer[])
) c(first_amount,second_amount,delivery_order,refund_legs,reinstate_legs);
insert into atum.principals(id,kind) select pg_temp.iap_owner(n),'human' from generate_series(20,34) n;
select atum_private.operator_apple_sandbox_allowlist(pg_temp.iap_owner(n),'test','forward-port r2 fixture',true,100)
  from generate_series(20,34) n;
insert into atum_private.apple_account_tokens(environment,owner,app_account_token)
select 'sandbox',pg_temp.iap_owner(n),pg_temp.iap_owner(n) from generate_series(20,34) n;

create function pg_temp.iap_deliver_cycle(c cycle_cases) returns void language plpgsql as $$
declare
  event integer; amount integer; tx text:=(567000+c.owner)::text;
begin
  perform pg_temp.iap_purchase(tx,c.owner);
  foreach event in array string_to_array(c.delivery_order,null)::integer[] loop
    amount:=case event when 1 then c.first_amount when 3 then c.second_amount end;
    perform pg_temp.iap_notice(tx,c.owner,c.owner*10+event,
      case when event=2 then 'REFUND_REVERSED' else 'REFUND' end,
      1800000000000+event*100000,
      case when amount=40 then '{"revocationType":"REFUND_PRORATED","revocationPercentage":40000}'
        else '{}' end::jsonb);
  end loop;
end $$;
select pg_temp.iap_deliver_cycle(c) from cycle_cases c;
select is(pg_temp.iap_available(owner),100::bigint-second_amount,
  format('cycle %s to %s, delivery %s: exact final balance',first_amount,second_amount,delivery_order))
from cycle_cases order by owner;
select ok((select coalesce(array_agg(l.amount order by a.ordinal) filter(where a.action='refund'),'{}')
      =c.refund_legs::bigint[]
    and coalesce(array_agg(l.amount order by a.ordinal) filter(where a.action='reinstate'),'{}')
      =c.reinstate_legs::bigint[]
  from atum_private.apple_refund_legs l join atum_private.apple_refund_adjustments a using(operation)
  where a.transaction_id=(567000+c.owner)::text),
  format('cycle %s to %s, delivery %s: exact refund and reinstatement legs',first_amount,second_amount,delivery_order))
from cycle_cases c order by owner;
select ok((select t.state='revoked' and t.support_reason is null
    and t.refund_event_at=to_timestamp(1800000300) and t.reversal_event_at=to_timestamp(1800000200)
    and t.refund_count=cardinality(c.refund_legs) and t.reinstate_count=cardinality(c.reinstate_legs)
  from atum_private.apple_transactions t where t.transaction_id=(567000+c.owner)::text),
  format('cycle %s to %s, delivery %s: latest dates, state and exact counts',first_amount,second_amount,delivery_order))
from cycle_cases c order by owner;

select is(pg_temp.iap_purchase('567032',32),'credited','fixture purchase for late reversal after direct reconciliation');
select pg_temp.iap_notice('567032',32,401,'REFUND',1800000100000);
select atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.iap_facts('567032',32)||
  '{"revocationDate":1800000300000,"revocationType":"REFUND_PRORATED","revocationPercentage":40000}');
select pg_temp.iap_notice('567032',32,402,'REFUND_REVERSED',1800000200000);
select is(pg_temp.iap_available(32),60::bigint,'late reversal re-applies the direct refund even without a notification UUID');

-- A refund without a token can still acquire the private binding either from a
-- subsequent verified delivery while revoked or from the verified reversal.
select pg_temp.iap_notice('567033',33,403,'REFUND',1800000100000,'{"appAccountToken":null}');
select is((pg_temp.iap_row('567033')).owner,null::uuid,'refund without a token leaves the purchase unbound');
select is(pg_temp.iap_purchase('567033',33),'revoked','purchase delivered while revoked cannot credit');
select is((pg_temp.iap_row('567033')).owner,pg_temp.iap_owner(33),'purchase delivered while revoked binds its owner');
select pg_temp.iap_notice('567033',33,404,'REFUND_REVERSED',1800000200000,'{"appAccountToken":null}');
select pg_temp.iap_notice('567034',34,405,'REFUND',1800000100000,'{"appAccountToken":null}');
select pg_temp.iap_notice('567034',34,406,'REFUND_REVERSED',1800000200000);
select ok((select t.owner=pg_temp.iap_owner(n) and t.state='received' and t.support_reason='reversal_redelivery_required'
    from atum_private.apple_transactions t where t.transaction_id=(567000+n)::text)
  and atum_private.account_deletion_blockers(pg_temp.iap_owner(n)) ? 'purchase_reconciliation_pending',
  format('refund-first purchase %s reopens with its owner and blocks deletion',n))
from generate_series(33,34) n;

-- A refund made by 0445 before the upgrade is reversed by 0571 (existing shape).
create function pg_temp.iap_legacy() returns boolean language sql as $$
  select exists(select 1 from atum_private.apple_refund_adjustments where transaction_id='567900')
$$;
select case when pg_temp.iap_legacy() then pg_temp.iap_notice('567900',900,34,'REFUND_REVERSED',1800000200000)::text end;
select case when pg_temp.iap_legacy() then
  is(pg_temp.iap_available(900),(pg_temp.iap_row('567900')).sandbox_micro_protons-40,
    'legacy 0445 refund reversal returns the 0445 debit (credit less the 40 spent)')
  else skip('no 0445-era refund on this shape',1) end;
select case when pg_temp.iap_legacy() then
  ok((pg_temp.iap_row('567900')).state='credited' and not exists(select 1 from atum_private.apple_refund_outstanding('sandbox','567900')),
    'legacy 0445 refund reversal closes the cycle with nothing outstanding')
  else skip('no 0445-era refund on this shape',1) end;

-- A Hermes (0457) rollback reinstalls the refreshed 0571 bodies, keeping the fence.
select is(pg_temp.iap_purchase('567012',12),'credited','r1 fixture: debt purchase credits');
select lives_ok($$select ledger.charge(pg_temp.iap_owner(12),40,'usage_model','iap-r1-spend','iap-r1-spend')$$,
  'r1 fixture: Hermes spend before the refund');
select pg_temp.iap_notice('567012',12,35,'REFUND',1800000100000);
select is(pg_temp.iap_available(12),(-40)::bigint,'r1 fixture: full refund after spend leaves refund debt');
select ok(position('usage_model' in ddl)=0 and position('greatest(b_promo,0)' in ddl)>0,
  'the saved pre-Hermes charge is the 0571 body without the Hermes kinds')
  from atum_private.hermes_usage_predecessors where name='charge';
select is(ddl,pg_get_functiondef('ledger._move(uuid,text,text,ledger.transfer_request[])'::regprocedure),
  'the saved pre-Hermes _move is the 0571 debt-fenced body')
  from atum_private.hermes_usage_predecessors where name='move';
select lives_ok((select ddl from atum_private.hermes_usage_predecessors where name='charge'),'the saved charge installs');
select ledger.topup(pg_temp.iap_owner(12),100,'iap-rollback-repay','iap-rollback-repay');
select ok((ledger._balances(pg_temp.iap_owner(12))->>'promo')='-40'
  and (ledger._balances(pg_temp.iap_owner(12))->>'paid')='100' and pg_temp.iap_available(12)=60,
  'rollback fixture has negative promo and enough paid to cover the charge');
select lives_ok($$select ledger.charge(pg_temp.iap_owner(12),50,'usage_email','iap-rollback-debt','iap-rollback-debt')$$,
  'after a simulated Hermes rollback, the saved charge can spend recovered net funds');
select ok((ledger._balances(pg_temp.iap_owner(12))->>'promo')='-40'
  and (ledger._balances(pg_temp.iap_owner(12))->>'paid')='50' and pg_temp.iap_available(12)=10,
  'the saved charge debits exactly 50 from paid and leaves negative promo alone');

select is((select count(*) from ledger.check_invariants() where not ok),0::bigint,'all ledger invariants pass with Apple and Hermes entries');
select is((select sum(amount) from ledger.pgledger_entries),0::numeric,'ledger entries stay zero-sum');
select * from finish();
rollback;
