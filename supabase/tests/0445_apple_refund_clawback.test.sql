begin;
select no_plan();
select ok(not exists(select 1 from pg_constraint where contype='f'
 and conrelid in ('atum_private.apple_refund_adjustments'::regclass,'atum_private.apple_refund_legs'::regclass)
 and confrelid in ('ledger.operations'::regclass,'ledger.pgledger_accounts'::regclass)),
 'refund receipts have no foreign keys into hot ledger tables');
-- Synthetic rows only; rolled back. Run against a disposable fully migrated DB.
create function pg_temp.owner(n integer) returns uuid language sql immutable as $$
 select ('44300000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid
$$;
insert into atum.principals(id,kind) select pg_temp.owner(n),'human' from generate_series(1,20) n;
insert into atum_private.apple_products(environment,product_id,pack_id,paid_micro_protons,bonus_micro_protons,enabled,catalog_version,enabled_from)
values('sandbox','com.atum.mobile.protons.refund_test','refund_test',80,20,true,1,'epoch');
create function pg_temp.facts(tx text,owner_id uuid) returns jsonb language sql as $$
 select jsonb_build_object('transactionId',tx,'originalTransactionId',tx,'environment','Sandbox',
   'type','Consumable','quantity',1,'appAccountToken',owner_id,
   'productId','com.atum.mobile.protons.refund_test','purchaseDate',1800000000000,'storefront','USA')
$$;
create function pg_temp.credit(tx text,owner_id uuid) returns void language plpgsql as $$
begin
 perform atum_private.operator_apple_sandbox_allowlist(owner_id,'test','0445');
 insert into atum_private.apple_account_tokens(environment,owner,app_account_token) values('sandbox',owner_id,owner_id) on conflict do nothing;
 perform atum.apple_record_transaction_v12('production','sandbox',owner_id,pg_temp.facts(tx,owner_id));
end $$;
create function pg_temp.notice(tx text,owner_id uuid,n integer,kind text default 'REFUND',at_ms bigint default 1800000100000)
returns jsonb language sql as $$
 select atum.apple_record_transaction_v12('production','sandbox',null,
   pg_temp.facts(tx,owner_id)||case when kind='REFUND' then jsonb_build_object('revocationDate',at_ms) else '{}'::jsonb end,
   jsonb_build_object('notificationUUID',pg_temp.owner(n+1000),'notificationType',kind,'signedDate',at_ms))
$$;
create function pg_temp.balance(owner_id uuid) returns bigint language sql as $$
 select (ledger._balances(owner_id)->>'available')::bigint
$$;
create function pg_temp.spend(owner_id uuid,amount bigint,k text) returns void language plpgsql as $$
begin
 perform ledger.settle_usage((ledger.hold(owner_id,amount,'usage',k)->>'hold')::uuid,amount,k||':settle');
end $$;
select pg_temp.credit('443001',pg_temp.owner(1));
select pg_temp.spend(pg_temp.owner(1),40,'443-partial');
select is(pg_temp.balance(pg_temp.owner(1)),60::bigint,'partial spend leaves 60');
-- Historical trial account ownership still matters after new trials were retired.
insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
values(44301,1,false,'default',100,100,1);
insert into atum.cloud_trials(owner,offer_version,state,starts_at,ends_at)
values(pg_temp.owner(1),44301,'active',clock_timestamp(),clock_timestamp()+interval '7 days');
select atum_private.cloud_trial_grant(pg_temp.owner(1),t,o) from atum.cloud_trials t
join atum.cloud_trial_offers o on o.version=t.offer_version where t.owner=pg_temp.owner(1) and t.offer_version=44301;
select ledger._move(gen_random_uuid(),'cloud_admission_hold','443-old-trial',array[ledger._tr(available_account,held_account,10)])
from ledger.cloud_trial_grants where owner=pg_temp.owner(1) and offer_version=44301;
select pg_temp.notice('443001',pg_temp.owner(1),1);
select is(pg_temp.balance(pg_temp.owner(1)),(-40)::bigint,'refund removes all 100 after partial spend');
select is((select state from atum_private.apple_transactions where transaction_id='443001'),'revoked','credited purchase revoked');
select is((select sum(amount)::bigint from atum_private.apple_refund_legs l join atum_private.apple_refund_adjustments a using(operation)
 where transaction_id='443001'),100::bigint,'exact original credit removed');
select pg_temp.notice('443001',pg_temp.owner(1),1);
select pg_temp.notice('443001',pg_temp.owner(1),2);
select atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.facts('443001',pg_temp.owner(1))||'{"revocationDate":1800000100000}');
select is(pg_temp.balance(pg_temp.owner(1)),(-40)::bigint,'UUID, different UUID and daily reconciliation apply once');
select is((select count(*) from atum_private.apple_refund_adjustments where transaction_id='443001'),1::bigint,'one adjustment');
select throws_ok($$select ledger.hold(pg_temp.owner(1),1,'usage','443-negative-usage')$$,'P0001','ledger_insufficient_protons','usage hold refused while negative');
select throws_ok($$select ledger.hold(pg_temp.owner(1),1,'purchase','443-negative-store')$$,'P0001','ledger_insufficient_protons','store purchase hold refused while negative');
select throws_ok($$select ledger.charge(pg_temp.owner(1),1,'agent_hire','443-hire','443-hire')$$,'P0001','ledger_insufficient_protons','agent hire refused');
select throws_ok($$select ledger.charge(pg_temp.owner(1),1,'agent_hire_renewal','443-renew','443-renew')$$,'P0001','ledger_insufficient_protons','agent renewal refused');
select throws_ok($$select ledger.charge(pg_temp.owner(1),1,'usage_storage','443-storage','443-storage')$$,'P0001','ledger_insufficient_protons','storage charge refused');
select throws_ok($$select ledger.charge(pg_temp.owner(1),1,'usage_email','443-email','443-email')$$,'P0001','ledger_insufficient_protons','email charge refused');
select throws_ok($$select ledger.charge_usage(pg_temp.owner(1),'personal','invite_email','message',1000,
 '2026-11-03T00:00:00Z','2026-11-04T00:00:00Z','email:443','443-meter')$$,
 'P0001','ledger_insufficient_protons','meter refuses negative total before recording negative charge/shortfall');
select throws_ok($$select ledger._move(gen_random_uuid(),'cloud_admission_hold','443-negative-trial',
 array[ledger._tr(available_account,held_account,1)]) from ledger.cloud_trial_grants where owner=pg_temp.owner(1) and offer_version=44301$$,
 'P0001','ledger_insufficient_protons','trial account cannot bypass negative owner wallet');
select lives_ok($$select ledger._move(gen_random_uuid(),'cloud_admission_settle','443-negative-trial-settle',
 array[ledger._tr(held_account,ledger._system('usage'),1)]) from ledger.cloud_trial_grants where owner=pg_temp.owner(1) and offer_version=44301$$,
 'historical trial held settlement succeeds despite debt');
select lives_ok($$select ledger._move(gen_random_uuid(),'cloud_admission_settle','443-trial-release',
 array[ledger._tr(held_account,available_account,9)]) from ledger.cloud_trial_grants where owner=pg_temp.owner(1) and offer_version=44301$$,
 'pure trial reservation release still works');
select pg_temp.notice('443001',pg_temp.owner(1),3,'REFUND_REVERSED',1800000200000);
select is(pg_temp.balance(pg_temp.owner(1)),60::bigint,'reversal restores exactly what was removed');
select ok(exists(select 1 from ledger.operations where reference='apple-sandbox:443001:reinstate:1' and kind='topup'),'spec reinstatement reference');
select pg_temp.notice('443001',pg_temp.owner(1),3,'REFUND_REVERSED',1800000200000);
select pg_temp.notice('443001',pg_temp.owner(1),4,'REFUND_REVERSED',1800000200000);
select pg_temp.notice('443001',pg_temp.owner(1),5);
select atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.facts('443001',pg_temp.owner(1))||'{"revocationDate":1800000100000}');
select is(pg_temp.balance(pg_temp.owner(1)),60::bigint,'duplicate reversal and stale daily refund cannot debit again');
select pg_temp.notice('443001',pg_temp.owner(1),6,'REFUND',1800000300000);
select pg_temp.notice('443001',pg_temp.owner(1),7,'REFUND_REVERSED',1800000400000);
select ok(exists(select 1 from ledger.operations where reference='apple-sandbox:443001:reinstate:2'),'second genuine cycle has ordinal 2');
select is(pg_temp.balance(pg_temp.owner(1)),60::bigint,'second genuine cycle conserves value');

select pg_temp.credit('443002',pg_temp.owner(2));
select pg_temp.spend(pg_temp.owner(2),100,'443-full');
select pg_temp.notice('443002',pg_temp.owner(2),8);
select is(pg_temp.balance(pg_temp.owner(2)),(-100)::bigint,'full spend then refund leaves -100');
select lives_ok($$select ledger.topup(pg_temp.owner(2),60,'443-repay-1','443-repay-1')$$,'credit can partially repay negative wallet');
select is(pg_temp.balance(pg_temp.owner(2)),(-40)::bigint,'partial repayment remains negative');
select is((select sum((item->>'amount')::bigint)::bigint
  from jsonb_array_elements(atum.matrix_wallet_history(pg_temp.owner(2),100,null,null)) item),
  pg_temp.balance(pg_temp.owner(2)),'statement net preserves signed refund debt');
-- A positive paid bucket must not bypass a negative total, even through low-level paths.
select throws_ok($$select ledger._move(gen_random_uuid(),'company_member_transfer','443-direct',array[
 ledger._tr((ledger._existing(pg_temp.owner(2))).paid,ledger._system('usage'),1)])$$,
 'P0001','ledger_insufficient_protons','company transfer shared gate checks total, not only positive bucket');
select ledger.topup(pg_temp.owner(2),50,'443-repay-2','443-repay-2');
select is((select sum((item->>'amount')::bigint)::bigint
  from jsonb_array_elements(atum.matrix_wallet_history(pg_temp.owner(2),100,null,null)) item),
  pg_temp.balance(pg_temp.owner(2)),'statement net reconciles recovered mixed-sign buckets');
select lives_ok($$select pg_temp.spend(pg_temp.owner(2),10,'443-recovered')$$,'net recovery permits spend using positive buckets');
select is(pg_temp.balance(pg_temp.owner(2)),0::bigint,'recovered wallet can spend only net available');
select throws_ok($$select ledger._move(gen_random_uuid(),'usage_email','443-overdraw',array[
 ledger._tr((ledger._existing(pg_temp.owner(2))).paid,ledger._system('usage'),1)])$$,
 'P0001','ledger_insufficient_protons','ordinary debit cannot create negative total');
select ok((select bool_and(not acc.allow_negative_balance) from ledger.principal_accounts a
 join ledger.pgledger_accounts acc on acc.id=any(ledger._ids(a))),'principal negative flags never relaxed');

select pg_temp.notice('443003',pg_temp.owner(3),9);
select is((select state from atum_private.apple_transactions where transaction_id='443003'),'revoked','never-seen refund creates revoked row');
select is(pg_temp.balance(pg_temp.owner(3)),0::bigint,'never-seen refund gives no credit');
select pg_temp.credit('443003',pg_temp.owner(3));
select pg_temp.notice('443003',pg_temp.owner(3),10,'REFUND_REVERSED',1800000200000);
select is(pg_temp.balance(pg_temp.owner(3)),0::bigint,'late purchase and reversal of unseen refund cannot mint value');

-- Reversal delivered before refund: retained notice is applied when refund arrives.
select pg_temp.credit('443004',pg_temp.owner(4));
select pg_temp.notice('443004',pg_temp.owner(4),11,'REFUND_REVERSED',1800000200000);
select pg_temp.notice('443004',pg_temp.owner(4),12);
select is(pg_temp.balance(pg_temp.owner(4)),100::bigint,'out-of-order reversal is not lost');
select is((select state from atum_private.apple_transactions where transaction_id='443004'),'credited','latest event wins after out-of-order delivery');

-- Existing reservations can settle or release while negative; neither debits available.
select pg_temp.credit('443005',pg_temp.owner(5));
create temp table refund_holds as select (ledger.hold(pg_temp.owner(5),20,'usage','443-prehold')->>'hold')::uuid id;
create temp table refund_release_hold as select (ledger.hold(pg_temp.owner(5),10,'usage','443-release-prehold')->>'hold')::uuid id;
select pg_temp.notice('443005',pg_temp.owner(5),13);
select lives_ok($$select ledger.settle_usage(id,1,'443-negative-settle') from refund_holds$$,
 'settling old hold succeeds while negative');
select is(pg_temp.balance(pg_temp.owner(5)),(-11)::bigint,'settlement returns unspent hold without deepening debt');
select lives_ok($$select ledger.release(id,'443-release') from refund_release_hold$$,'hold release remains possible while negative');
select is(pg_temp.balance(pg_temp.owner(5)),(-1)::bigint,'released reservation repays corresponding debt; settled charge remains');

select pg_temp.credit('443008',pg_temp.owner(8));
create temp table refund_purchase_hold as select (ledger.hold(pg_temp.owner(8),20,'purchase','443-store-prehold')->>'hold')::uuid id;
create temp table refund_purchase_release as select (ledger.hold(pg_temp.owner(8),10,'purchase','443-store-release-prehold')->>'hold')::uuid id;
select pg_temp.notice('443008',pg_temp.owner(8),15);
select lives_ok($$select ledger.settle_purchase(id,pg_temp.owner(10),'443-store-order','443-store-settle') from refund_purchase_hold$$,
 'settling old Store purchase succeeds while negative');
select is(pg_temp.balance(pg_temp.owner(8)),(-30)::bigint,'Store settlement leaves available debt unchanged');
select lives_ok($$select ledger.release(id,'443-store-release') from refund_purchase_release$$,'Store reservation can be released');

-- Real oldest-first cloud expiry must advance past a debt owner.
select pg_temp.credit('443011',pg_temp.owner(11));
select ledger.topup(pg_temp.owner(12),100,'443-cloud-other','443-cloud-other');
create temp table cloud_holds as
select n,(ledger.hold(pg_temp.owner(n),20,'usage','443-cloud-'||n)->>'hold')::uuid id from generate_series(11,12) n;
insert into atum.cloud_wallet_compute_credits(owner,available_seconds,held_seconds)
select pg_temp.owner(n),10,10 from generate_series(11,12) n;
-- compute_funding is NOT NULL since 0234; a wallet reservation whose compute
-- seconds are held in cloud_wallet_compute_credits is 'credits' (0234 backfill).
insert into atum.cloud_admission_reservations(id,owner,agent,subject,idempotency_key,fingerprint,funding,wallet_hold,
 ceiling_micro_protons,compute_seconds,expires_at,compute_funding)
select pg_temp.owner(n+200),pg_temp.owner(n),pg_temp.owner(n),'{}','443-cloud-'||n,'test','wallet',id,20,10,
 clock_timestamp()-interval '2 hours'+(n-11)*interval '1 hour','credits' from cloud_holds;
insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons)
select pg_temp.owner(n+200),'call','default',20 from generate_series(11,12) n;
select pg_temp.notice('443011',pg_temp.owner(11),21);
select is(pg_temp.balance(pg_temp.owner(11)),(-20)::bigint,'expired cloud owner starts in debt');
select is(atum.cloud_admission_expire(100),2,'cloud expiry succeeds for debt owner and queued other owner');
select is((select count(*) from atum.cloud_admission_reservations where state='settled'),2::bigint,'both expired reservations durably settled');
select is((select sum(settled_model_micro_protons) from atum.cloud_admission_reservations),40::numeric,'unknown model calls charged at reserved ceiling');
select is(pg_temp.balance(pg_temp.owner(11)),(-20)::bigint,'cloud settlement cannot deepen available debt');
select is((select state from ledger.holds where id=(select id from cloud_holds where n=12)),'settled','queued healthy cloud hold settles');

-- Gateway caller loops one stale hold at a time. More than its 20-row window
-- of debt-user holds must drain, allowing the healthy owner behind them to settle.
select pg_temp.credit('443013',pg_temp.owner(13));
select ledger.topup(pg_temp.owner(14),100,'443-stale-other','443-stale-other');
create temp table stale_holds as select n,(ledger.hold(pg_temp.owner(13),1,'usage','443-stale-'||n)->>'hold')::uuid id
 from generate_series(1,21) n;
insert into stale_holds select 22,(ledger.hold(pg_temp.owner(14),1,'usage','443-stale-last')->>'hold')::uuid;
update ledger.holds h set created_at=now()-interval '3 hours'+s.n*interval '1 minute' from stale_holds s where h.id=s.id;
select pg_temp.notice('443013',pg_temp.owner(13),22);
select is(ledger.settle_stale_usage_hold(interval '1 hour'),(select id from stale_holds where n=1),'first stale debt hold settles');
create function pg_temp.drain_stale() returns integer language plpgsql as $$
declare n integer:=0;
begin
 while ledger.settle_stale_usage_hold(interval '1 hour') is not null loop
   n:=n+1; if n>100 then raise exception 'stale drain failed to terminate'; end if;
 end loop;
 return n;
end $$;
select is(pg_temp.drain_stale(),21,'gateway loop drains remaining 20 debt holds and healthy hold');
select is((select count(*) from ledger.holds where id in(select id from stale_holds) and state='settled'),22::bigint,'all stale holds settled, none starved');
select is((select state from ledger.holds where id=(select id from stale_holds where n=22)),'settled','other owner behind 21 debt holds settles');
select is(pg_temp.balance(pg_temp.owner(13)),(-21)::bigint,'stale settlement leaves available debt unchanged');

-- R2 arrives while R1 is still revoked; delayed S1 must drain the newer refund.
select pg_temp.credit('443015',pg_temp.owner(15));
select pg_temp.notice('443015',pg_temp.owner(15),23,'REFUND',1800000100000);
select pg_temp.notice('443015',pg_temp.owner(15),24,'REFUND',1800000300000);
-- 0445 retained R2 undelivered. 0571 (review r1) records it in the open cycle:
-- full R2 equals the outstanding debit, so it adds no leg and flags support.
select case when to_regprocedure('atum_private.apple_refund_outstanding(text,text)') is null then
 ok(exists(select 1 from atum_private.apple_notifications where notification_uuid=pg_temp.owner(1024))
 and not exists(select 1 from atum_private.apple_refund_deliveries where notification_uuid=pg_temp.owner(1024)),
 'second refund retained and pending while already revoked')
 else ok(exists(select 1 from atum_private.apple_refund_deliveries where notification_uuid=pg_temp.owner(1024))
 and (select support_reason from atum_private.apple_transactions where transaction_id='443015')='refund_reconciliation_required',
 'second refund recorded in the open cycle and flagged for reconciliation (0571)') end;
select pg_temp.notice('443015',pg_temp.owner(15),25,'REFUND_REVERSED',1800000200000);
select is((select state from atum_private.apple_transactions where transaction_id='443015'),'revoked','newest pending refund wins over delayed reinstatement');
select is(pg_temp.balance(pg_temp.owner(15)),0::bigint,'second refund removes reinstated credit');
select is((select refund_count from atum_private.apple_transactions where transaction_id='443015'),2,
  'second refund has the next ordinal after the delayed reversal');
select ok(exists(select 1 from atum_private.apple_refund_deliveries where notification_uuid=pg_temp.owner(1024)), 'pending second refund marked delivered with effect');

select pg_temp.notice('443016',pg_temp.owner(16),26,'REFUND_REVERSED',1800000200000);
select is((select state from atum_private.apple_transactions where transaction_id='443016'),'received','early reversal leaves received state unchanged');
select ok(exists(select 1 from atum_private.apple_notifications where notification_uuid=pg_temp.owner(1026)), 'early reversal retained');
select pg_temp.credit('443016',pg_temp.owner(16));
select is(pg_temp.balance(pg_temp.owner(16)),100::bigint,'legitimate later purchase still credits after early reversal');

-- Disabled Sandbox purchaser still gets refunds; no new sandbox credit/quota.
select pg_temp.credit('443006',pg_temp.owner(6));
select atum_private.operator_apple_sandbox_allowlist(pg_temp.owner(6),'test','disabled',false);
select lives_ok($$select pg_temp.notice('443006',pg_temp.owner(6),14)$$,'refund accepted after allowlist disabled');
select is((select credited_micro_protons from atum_private.apple_sandbox_usage where principal=pg_temp.owner(6)),100::bigint,'refund never resets lifetime quota');
select throws_ok($$select ledger.reverse(sandbox_operation,'test','test','443-generic') from atum_private.apple_transactions where transaction_id='443006'$$,
 'P0001','ledger_not_reversible','generic reversal cannot double-refund Apple credit');

select pg_temp.credit('443009',pg_temp.owner(9));
select pg_temp.notice('443009',pg_temp.owner(9),16);
update atum.principals set state='suspended' where id=pg_temp.owner(9);
select atum_private.apple_tombstone_account(pg_temp.owner(9));
select pg_temp.notice('443009',pg_temp.owner(9),17,'REFUND_REVERSED',1800000200000);
select is(pg_temp.balance(pg_temp.owner(9)),0::bigint,'tombstoned owner cannot receive reinstatement');
select is((select state from atum_private.apple_transactions where transaction_id='443009'),'revoked','tombstoned refund remains revoked');

-- Production-shaped credit fixture uses the closed path, never changes the checkout gate.
insert into atum_private.apple_products(environment,product_id,pack_id,paid_micro_protons,bonus_micro_protons,enabled,catalog_version,enabled_from)
values('production','com.atum.mobile.protons.refund_test','refund_test',80,20,true,1,'epoch');
insert into atum_private.apple_account_tokens(environment,owner,app_account_token) values('production',pg_temp.owner(7),pg_temp.owner(7));
select atum.apple_record_transaction_v12('production','production',pg_temp.owner(7),pg_temp.facts('443007',pg_temp.owner(7))||'{"environment":"Production","storefront":"VNM"}');
select pg_temp.spend(pg_temp.owner(7),100,'443-prod-full');
select atum.apple_record_transaction_v12('production','production',null,pg_temp.facts('443007',pg_temp.owner(7))||'{"environment":"Production","revocationDate":1800000100000}');
select is(pg_temp.balance(pg_temp.owner(7)),(-100)::bigint,'two-leg production refund removes exact total');
select is((select count(*) from atum_private.apple_refund_legs l join atum_private.apple_refund_adjustments a using(operation)
 where transaction_id='443007'),2::bigint,'original production paid and bonus legs both reclaimed');
select is((select count(*) from jsonb_array_elements(atum.matrix_wallet_history(pg_temp.owner(7),100,null,null)) x
 where x->>'kind'='reversal'),1::bigint,'wallet history shows one total refund');
select ok(not exists(select 1 from jsonb_array_elements(atum.matrix_wallet_history(pg_temp.owner(7),100,null,null)) x
 where x->>'reference' like 'apple-%'),'history does not expose bucket references');
select ok((select apple_checkout_enabled from atum_private.apple_checkout_settings where environment='production'),'Production checkout open (0624)');
select lives_ok($$update atum_private.apple_checkout_settings set apple_checkout_enabled=true where environment='production'$$,
 'Production checkout pre-launch constraint lifted (0624)');
select ok(not has_function_privilege('authenticated','atum.apple_refund_transaction(text,text,uuid)','execute'),'refund service-only');
select ok(not has_function_privilege('service_role','ledger._move(uuid,text,text,ledger.transfer_request[])','execute'),'service cannot forge debt authority');
select ok(not has_table_privilege('service_role','atum_private.apple_refund_adjustments','insert'),'service cannot forge adjustment rows');
select ok(not exists(select 1 from ledger.check_invariants() where not ok),'window-check ledger invariants hold');
select is((select sum(balance) from ledger.pgledger_accounts),0::numeric,'all account balances sum to zero');
select is((select sum(amount) from ledger.pgledger_entries),0::numeric,'all entries sum to zero');
select ok(not exists(select 1 from ledger.pgledger_accounts a where balance<>(select coalesce(sum(amount),0)
 from ledger.pgledger_entries e where e.account_id=a.id)),'stored balances equal entry sums');
select * from finish();
rollback;
