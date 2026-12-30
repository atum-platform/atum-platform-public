begin;
select plan(28);

select is(count(*)::integer,4,'only service_role can claim reconciliation candidates')
from (values ('anon'),('authenticated'),('ledger_service'),('service_role')) r(role_name)
where has_function_privilege(role_name,'atum.apple_reconciliation_candidates(integer)','EXECUTE') = (role_name='service_role');
select throws_ok($$select atum.apple_reconciliation_candidates(null)$$,'P0001','apple_invalid','null limit refused');
select throws_ok($$select atum.apple_reconciliation_candidates(0)$$,'P0001','apple_invalid','zero limit refused');
select throws_ok($$select atum.apple_reconciliation_candidates(501)$$,'P0001','apple_invalid','unbounded limit refused');

-- Fixture rows only; states are inserted directly (the guard trigger covers updates).
insert into atum_private.apple_transactions(environment,transaction_id,state,support_reason,updated_at) values
  ('sandbox','576001','received','reversal_redelivery_required',now()-interval '3 hours'),
  ('sandbox','576002','needs_support','purchase_check_failed',now()-interval '2 hours'),
  ('sandbox','576003','revoked','refund_reconciliation_required',now()-interval '1 hour'),
  ('sandbox','576004','revoked',null,now()-interval '1 hour'),
  ('sandbox','576005','received',null,now()),
  ('production','576101','needs_support','purchase_check_failed',now()-interval '4 hours');

select is(atum.apple_reconciliation_candidates(1)->0->>'transactionId','576001','the limit picks the oldest updated row first');
select is((select count(*) from atum_private.apple_transactions
  where transaction_id in ('576002','576003') and reconciliation_checked_at is null),2::bigint,
  'a single claim leaves other eligible rows unstamped');
select is(atum.apple_reconciliation_candidates(1),
  '[{"environment":"sandbox","transactionId":"576002","state":"needs_support"}]'::jsonb,
  'an immediate rerun can claim the untouched support row');
select is((select reconciliation_checked_at from atum_private.apple_transactions where transaction_id='576003'),
  null::timestamptz,'claiming the support row leaves the refund row unstamped');
select is(atum.apple_reconciliation_candidates(1),
  '[{"environment":"sandbox","transactionId":"576003","state":"revoked"}]'::jsonb,
  'the refund row remains eligible for its own claim');
select ok((select bool_and(reconciliation_checked_at is not null) from atum_private.apple_transactions
  where transaction_id in ('576001','576002','576003')),'claimed rows are stamped');
select ok((select bool_and(updated_at<now()-interval '30 minutes') from atum_private.apple_transactions
  where transaction_id in ('576001','576002','576003')),'claiming never bumps updated_at or the settle window');
select is((select state from atum_private.apple_transactions where transaction_id='576001'),'received','claiming never changes state');
select is(atum.apple_reconciliation_candidates(10),'[]'::jsonb,'recently claimed, Production and unflagged rows stay out of the queue');
update atum_private.apple_transactions set reconciliation_checked_at=now()-interval '23 hours'
  where transaction_id='576002';
select is(atum.apple_reconciliation_candidates(10),'[]'::jsonb,'needs_support stays on cooldown for 24 hours after claim');
update atum_private.apple_transactions set reconciliation_checked_at=
  now()-case when transaction_id='576002' then interval '25 hours' else interval '11 minutes' end
  where transaction_id in ('576001','576002');
select is(atum.apple_reconciliation_candidates(2),
  '[{"environment":"sandbox","transactionId":"576002","state":"needs_support"},
    {"environment":"sandbox","transactionId":"576001","state":"received"}]'::jsonb,
  'expired support rotates first and received still retries after ten minutes');

-- Use the same verified-facts RPC as Shell. A synthetic Sandbox purchase can
-- settle promo only, and changing the refund event never issues a second credit.
insert into atum.principals(id,kind) values ('57600000-0000-4000-8000-000000000001','human');
select atum_private.operator_apple_sandbox_allowlist('57600000-0000-4000-8000-000000000001','test','IAP-2 fixture',true,200);
insert into atum_private.apple_account_tokens(environment,owner,app_account_token)
values ('sandbox','57600000-0000-4000-8000-000000000001','57600000-0000-4000-8000-000000000001');
insert into atum_private.apple_products(environment,product_id,pack_id,paid_micro_protons,bonus_micro_protons,enabled,catalog_version,enabled_from)
values ('sandbox','com.atum.mobile.protons.reconciliation_test','reconciliation_test',80,20,true,1,'epoch');
create function pg_temp.reconciliation_facts(tx text) returns jsonb language sql as $$
  select jsonb_build_object('transactionId',tx,'originalTransactionId',tx,'environment','Sandbox',
    'type','Consumable','quantity',1,'appAccountToken','57600000-0000-4000-8000-000000000001',
    'storefront','USA','productId','com.atum.mobile.protons.reconciliation_test','purchaseDate',1800000000000)
$$;
create function pg_temp.reconciliation_balance() returns bigint language sql as $$
  select (ledger._balances('57600000-0000-4000-8000-000000000001')->>'available')::bigint
$$;
create function pg_temp.reconciliation_notice(tx text, id uuid, kind text, event_at bigint, facts jsonb)
returns jsonb language sql as $$
  select atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.reconciliation_facts(tx)||facts,
    jsonb_build_object('notificationUUID',id,'notificationType',kind,'signedDate',event_at))
$$;

select is(atum.apple_record_transaction_v12('production','sandbox','57600000-0000-4000-8000-000000000001',
  pg_temp.reconciliation_facts('576200'))->>'state','credited','fixture Sandbox purchase credits promo');
select pg_temp.reconciliation_notice('576200','57600000-0000-4000-8000-000000000002','REFUND',1800000100000,
  '{"revocationDate":1800000100000,"revocationType":"REFUND_PRORATED"}');
select is(pg_temp.reconciliation_balance(),100::bigint,'ambiguous partial refund moves no value');
select is((select support_reason from atum_private.apple_transactions where transaction_id='576200'),
  'refund_reconciliation_required','ambiguous refund is flagged for lookup');
select atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.reconciliation_facts('576200')||
  '{"revocationDate":1800000100000,"revocationType":"REFUND_PRORATED","revocationPercentage":25000}');
select is(pg_temp.reconciliation_balance(),75::bigint,'fresh same-event facts debit only the verified share');
select ok((select state='revoked' and refund_revocation_percentage=25000 and support_reason is null
  from atum_private.apple_transactions where transaction_id='576200'),'repair updates the refund evidence and clears the flag');
select atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.reconciliation_facts('576200')||
  '{"revocationDate":1800000100000,"revocationType":"REFUND_FULL"}');
select is(pg_temp.reconciliation_balance(),75::bigint,'same-event replay cannot change a known fraction');
select atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.reconciliation_facts('576200'));
select is(pg_temp.reconciliation_balance(),75::bigint,'absence of a revocation date does not restore a revoked purchase');
select pg_temp.reconciliation_notice('576200','57600000-0000-4000-8000-000000000003','REFUND_REVERSED',1800000200000,'{}');
select is(pg_temp.reconciliation_balance(),100::bigint,'verified reversal restores the actual reconciled debit');
select is(atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.reconciliation_facts('576200')||
  '{"revocationDate":1800000100000,"revocationType":"REFUND_PRORATED","revocationPercentage":25000}')->>'state',
  'already_credited','stale revocation facts report the existing credit');
select is(pg_temp.reconciliation_balance(),100::bigint,'stale transaction facts cannot reopen a reversed refund');

select pg_temp.reconciliation_notice('576201','57600000-0000-4000-8000-000000000004','REFUND',1800000100000,
  '{"revocationDate":1800000100000}');
select pg_temp.reconciliation_notice('576201','57600000-0000-4000-8000-000000000005','REFUND_REVERSED',1800000200000,'{}');
select is(atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.reconciliation_facts('576201'))->'creditApplied',
  'true'::jsonb,'callerless redelivery reports the credit this call applied');
select is(atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.reconciliation_facts('576201'))->'creditApplied',
  'false'::jsonb,'callerless replay reports that the credit already existed');
select is(pg_temp.reconciliation_balance(),200::bigint,'current facts redeliver a reopened first purchase exactly once');

select * from finish();
rollback;
