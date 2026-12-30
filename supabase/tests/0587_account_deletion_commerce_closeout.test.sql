-- Local/hosted disposable DB only. Synthetic Apple and ledger fixtures; no
-- external effects. Requires 0570/0571 (Apple forward port) and 0573/0587.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
create function pg_temp.err(q text) returns text language plpgsql as $$
begin execute q;return 'no error';exception when others then return sqlerrm;end $$;
create function pg_temp.step(p_request text,p_event text,p_note text) returns text language sql as $$
 select atum_private.account_deletion_operator_step(current_setting(p_request)::uuid,'commerce',p_event,
   'ops.d4.test',p_note) $$;
create function pg_temp.refund(p_key text,p_outcome text,p_digest text) returns jsonb language sql as $$
 select atum_private.account_deletion_operator_commerce_refund(current_setting('d4.request')::uuid,
   'ops.d4.test',p_key,p_outcome,p_digest) $$;
create function pg_temp.accept(p_owner text,p_request text,p_subject text) returns void language plpgsql as $$
begin
 perform set_config(p_request,gen_random_uuid()::text,true);
 insert into atum_private.account_deletion_requests(id,principal,idempotency_key,body_digest,recovery_bearer_hash,
  status_token_hash,mas_subject,completes_by,apple_code_presented)
  values(current_setting(p_request)::uuid,current_setting(p_owner)::uuid,'d4'||p_subject,repeat('a',64),
   encode(sha256(convert_to(p_subject,'UTF8')),'hex'),repeat('c',64),p_subject,clock_timestamp()+interval '29 days',false);
 update atum.principals set state='deleting' where id=current_setting(p_owner)::uuid;
 perform atum.account_deletion_confirm_lock(current_setting(p_request)::uuid,repeat('c',64));
 insert into atum_private.account_deletion_steps(request,system,ordinal)
  select current_setting(p_request)::uuid,s,o from unnest(array['turns_and_cloud','apps_and_agents','drive',
   'knowledge','storage','commerce','apple_and_google','matrix','telemetry','principal']) with ordinality t(s,o);
end $$;
-- Explicit legacy absence. The fixture bypasses the verifier-login trigger only.
create function pg_temp.legacy_absent(p_owner text,p_request text) returns void language plpgsql as $$
begin
 alter table atum_private.account_deletion_legacy_bindings disable trigger account_deletion_legacy_binding_writer;
 insert into atum_private.account_deletion_legacy_bindings(request,principal,verified_by,evidence_digest)
  values(current_setting(p_request)::uuid,current_setting(p_owner)::uuid,'d4.fixture',repeat('e',64));
 alter table atum_private.account_deletion_legacy_bindings enable trigger account_deletion_legacy_binding_writer;
end $$;
create function pg_temp.apple_credit(p_owner text,p_tx text,p_amount bigint,p_age interval) returns void language sql as $$
 insert into atum_private.apple_transactions(environment,transaction_id,original_transaction_id,product_id,owner,
   state,purchase_date,paid_micro_protons,bonus_micro_protons,paid_operation)
 values('production',p_tx,p_tx,'com.atum.mobile.protons.100k',current_setting(p_owner)::uuid,'credited',
   clock_timestamp()-p_age,p_amount,0,(ledger.topup_apple(current_setting(p_owner)::uuid,p_amount,
     'apple-production:'||p_tx,'d4-apple-'||p_tx)->>'operation')::uuid) $$;
-- Verified refunds and reversals through the installed Apple reconciler.
create function pg_temp.apple_event(p_tx text,p_type text,p_signed_at timestamptz,p_percentage integer default null)
returns void language plpgsql as $$
declare n uuid:=gen_random_uuid();
begin
 insert into atum_private.apple_notifications(notification_uuid,environment,notification_type,transaction_id,
   signed_date,evidence)
 values(n,'production',p_type,p_tx,p_signed_at,jsonb_build_object('transaction',jsonb_strip_nulls(
   jsonb_build_object('revocationDate',floor(extract(epoch from p_signed_at)*1000),
     'revocationType',case when p_percentage is not null then 'REFUND_PRORATED' end,
     'revocationPercentage',p_percentage))));
 perform atum.apple_refund_transaction('production',p_tx,n);
end $$;
create function pg_temp.apple_refund(p_tx text) returns void language sql as $$
 select pg_temp.apple_event(p_tx,'REFUND',clock_timestamp()) $$;
create function pg_temp.principal_ready(p_request text) returns void language plpgsql as $$
declare r uuid:=current_setting(p_request)::uuid;
begin
 perform atum_private.account_deletion_operator_prepare(r,'ops.d4.test');
 perform atum_private.account_deletion_operator_shutdown(r,'ops.d4.test',
  atum_private.account_deletion_runtime_bindings(r),
  '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}');
 -- Keep the real S10 receipt and eraser path. This fixture already verified S6
 -- and has no external dependencies to exercise in the other steps.
 update atum_private.account_deletion_steps set state=case when system='principal' then 'running' else 'done' end
  where request=r and system<>'commerce';
end $$;
create function pg_temp.finish_principal(p_request text) returns text language sql as $$
 select atum_private.account_deletion_operator_step(current_setting(p_request)::uuid,
  'principal','verified','ops.d4.test',null) $$;
create function pg_temp.close(p_request text,p_evidence text) returns jsonb language sql as $$
 select atum_private.account_deletion_operator_commerce_close(current_setting(p_request)::uuid,
  'ops.d4.test',p_evidence) $$;

-- Funded wallet: 300 other paid, Apple Production 500 (older) and 400 (newer),
-- 100 spent from paid, then 50 promo. Paid 1100 = 400 + 500 + 200 other.
select set_config('d4.owner',atum.matrix_resolve_principal_named('https://d4.test','D4OWNER583','D4 Person')->>'principal',true);
select ledger.topup(current_setting('d4.owner')::uuid,300,'d4-payos-583','d4-payos-583');
select pg_temp.apple_credit('d4.owner','58310001',500,interval '2 days');
select pg_temp.apple_credit('d4.owner','58310002',400,interval '1 day');
select ledger.charge(current_setting('d4.owner')::uuid,100,'agent_hire','d4-spend-583','d4-spend-583');
select ledger.grant_promo(current_setting('d4.owner')::uuid,50,'d4-promo-583','d4-promo-583');

select is((select closeout_enabled from atum_private.account_deletion_commerce_settings),false,
 'the D4 closeout is default-off');
select is(atum_private.account_deletion_protons(current_setting('d4.owner')::uuid),
 '{"availableMicroProtons":1150,"refundEligible":true}'::jsonb,'the disclosure keeps the D1 contract keys');
select is(atum_private.account_deletion_refund_decision(current_setting('d4.owner')::uuid)->'apple',
 jsonb_build_array(
  jsonb_build_object('environment','production','transactionId','58310002','creditedPaidMicroProtons',400,
   'unspentPaidMicroProtons',400,'purchasedAt',(select purchase_date from atum_private.apple_transactions
     where environment='production' and transaction_id='58310002')),
  jsonb_build_object('environment','production','transactionId','58310001','creditedPaidMicroProtons',500,
   'unspentPaidMicroProtons',500,'purchasedAt',(select purchase_date from atum_private.apple_transactions
     where environment='production' and transaction_id='58310001'))),
 'the decision allocates the paid balance to Apple Production credits newest first');
select ok((select (d->>'otherPaidUnspentMicroProtons')::bigint=200 and (d->>'promoExpiresMicroProtons')::bigint=50
  from (select atum_private.account_deletion_refund_decision(current_setting('d4.owner')::uuid) d) x),
 'the paid remainder is other paid and promo is never refundable');

select pg_temp.accept('d4.owner','d4.request','D4OWNER583');
select is(pg_temp.step('d4.request','start',null),'running','S6 starts');
select is(pg_temp.err($$select atum_private.account_deletion_operator_commerce_decide(
 current_setting('d4.request')::uuid,'ops.d4.test')$$),'account_deletion_commerce_closeout_disabled',
 'decide is refused while the closeout is off');
select is(pg_temp.err($$select pg_temp.step('d4.request','verified','commerce_closeout_verified')$$),
 'account_deletion_commerce_d4_required','S6 refuses the closeout note while the closeout is off');
select is(pg_temp.err($$select pg_temp.step('d4.request','verified','commerce_empty_verified')$$),
 'account_deletion_commerce_d4_required','the 0573 empty proof still refuses a funded wallet');

update atum_private.account_deletion_commerce_settings set closeout_enabled=true;
-- Unresolved commerce blocks before any decision.
insert into atum_private.apple_transactions(environment,transaction_id,owner,state)
 values('production','58310003',current_setting('d4.owner')::uuid,'needs_support');
select is(pg_temp.err($$select atum_private.account_deletion_operator_commerce_decide(
 current_setting('d4.request')::uuid,'ops.d4.test')$$),'account_deletion_commerce_unresolved',
 'an Apple transaction needing support blocks the decision');
select ok(atum_private.account_deletion_commerce_unresolved(current_setting('d4.request')::uuid)
  @> array['apple_reconciliation_required','legacy_identity_unverified','purchase_reconciliation_pending'],
 'unresolved codes name the Apple reconciliation and the missing legacy verdict');
delete from atum_private.apple_transactions where environment='production' and transaction_id='58310003';
select pg_temp.legacy_absent('d4.owner','d4.request');
select is(atum_private.account_deletion_commerce_unresolved(current_setting('d4.request')::uuid),'{}'::text[],
 'nothing is unresolved once support and legacy are settled');

select is(atum_private.account_deletion_operator_commerce_decide(current_setting('d4.request')::uuid,'ops.d4.test')
 ->>'state','refund_pending','a funded wallet starts refund-first');
select is((select array_agg(refund_key||'='||unspent_micro_protons order by refund_key)
  from atum_private.account_deletion_commerce_refunds where request=current_setting('d4.request')::uuid),
 array['apple:production:58310001=500','apple:production:58310002=400','other_paid=200'],
 'each eligible unspent source is marked for refund');
select is(pg_temp.err($$select atum_private.account_deletion_operator_commerce_close(
 current_setting('d4.request')::uuid,'ops.d4.test',repeat('f',64))$$),'account_deletion_commerce_refund_pending',
 'wallet closure waits for every refund line');
select is(pg_temp.err($$select pg_temp.step('d4.request','verified','commerce_closeout_verified')$$),
 'account_deletion_commerce_d4_required','S6 waits for the closed receipt');
select is(pg_temp.err($$select pg_temp.refund('apple:production:58310002','apple_refund_declined',null)$$),
 'account_deletion_commerce_evidence_required','a refund line without evidence stays unresolved');
select is(pg_temp.err($$select pg_temp.refund('apple:production:58310002','apple_refunded',repeat('1',64))$$),
 'account_deletion_commerce_refund_unverified','an Apple refund must be in the ledger first');
select is(pg_temp.err($$select pg_temp.refund('apple:production:58310002','support_refunded',repeat('1',64))$$),
 'account_deletion_commerce_refund_unverified','an Apple line takes only Apple outcomes');

select pg_temp.apple_refund('58310002');
select ok((select state='revoked' and refund_paid_micro_protons=400 from atum_private.apple_transactions
  where environment='production' and transaction_id='58310002'),'the existing Apple refund path debits the credit');
select is(pg_temp.refund('apple:production:58310002','apple_refunded',repeat('1',64))->>'state','refund_pending',
 'a verified Apple refund resolves its line');
select is(pg_temp.refund('apple:production:58310002','apple_refunded',repeat('1',64))->>'state','refund_pending',
 'an identical resolution replays');
select is(pg_temp.err($$select pg_temp.refund('apple:production:58310002','refund_not_requested',repeat('1',64))$$),
 'account_deletion_commerce_refund_conflict','a different resolution conflicts');
select is(pg_temp.refund('apple:production:58310001','refund_not_requested',repeat('2',64))->>'state','refund_pending',
 'the person may decline a refund, with evidence');
-- This unrelated debit clears the old aggregate balance test. It has no
-- order-linked transfer receipt.
select ledger.reverse((select id from ledger.operations where kind='topup' and idempotency_key='d4-payos-583'),
 'fixture generic debit','ops.d4.test','d4-generic-debit-583');
select is(pg_temp.err($$select pg_temp.refund('other_paid','support_refunded',repeat('3',64))$$),
 'account_deletion_commerce_refund_unverified','an unrelated debit cannot certify a payOS refund even after the paid balance fell');
select is(pg_temp.refund('other_paid','support_refund_declined',repeat('3',64))->>'state','ready',
 'the last resolution makes the closeout ready');

select is(pg_temp.err($$select atum_private.account_deletion_operator_commerce_close(
 current_setting('d4.request')::uuid,'ops.d4.test',null)$$),'account_deletion_commerce_evidence_required',
 'legacy commerce closeout needs its evidence digest');
select ok((select c->>'state'='closed' and c->>'walletDisposition'='expired'
   and (c->>'retainedDebtMicroProtons')::bigint=0 and jsonb_array_length(c->'expiries')=1
   and (c#>>'{expiries,0,paidMicroProtons}')::bigint=400 and (c#>>'{expiries,0,promoMicroProtons}')::bigint=50
 from (select atum_private.account_deletion_operator_commerce_close(current_setting('d4.request')::uuid,
   'ops.d4.test',repeat('f',64)) c) x),'closure expires the remaining paid and promo Protons');
select is(ledger._balances(current_setting('d4.owner')::uuid),
 '{"paid":0,"earned":0,"promo":0,"held":0,"available":0}'::jsonb,'the wallet is empty');
select ok(exists(select 1 from ledger.operations o join atum_private.account_deletion_commerce_expiries e on e.operation=o.id
  where o.kind='account_closure' and o.principal=current_setting('d4.owner')::uuid
    and e.request=current_setting('d4.request')::uuid),'the expiry is a recorded ledger operation');
select ok((select ok from ledger.check_invariants() where check_name='balanced'),'the ledger stays balanced');
select is(jsonb_array_length(atum_private.account_deletion_operator_commerce_close(
   current_setting('d4.request')::uuid,'ops.d4.test',repeat('f',64))->'expiries'),1,
 'closing again is idempotent');
select is(pg_temp.step('d4.request','verified','commerce_closeout_verified'),'done',
 'S6 completes on the closed receipt');
select ok((select count(*)=3 and bool_and(outcome is not null and evidence_digest is not null)
  from atum_private.account_deletion_commerce_refunds where request=current_setting('d4.request')::uuid)
  and exists(select 1 from atum_private.account_deletion_commerce_closeouts where request=current_setting('d4.request')::uuid
    and decision->'apple'->0->>'transactionId'='58310002' and legacy_evidence_digest=repeat('f',64)),
 'refund lines, Apple transaction IDs and the decision snapshot are retained');

-- A reversal after S6 must block both re-close and S10. Explicit redecision
-- retains the old receipt and records a new disposition for restored value.
select atum_private.account_deletion_operator_legacy(
 current_setting('d4.request')::uuid,'ops.d4.test',null,null);
select pg_temp.principal_ready('d4.request');
select pg_temp.apple_event('58310002','REFUND_REVERSED',clock_timestamp()+interval '1 second');
select is(pg_temp.err($$select pg_temp.close('d4.request',repeat('f',64))$$),
 'account_deletion_commerce_decision_stale','re-close refuses a refund receipt from a reversed cycle');
select is(pg_temp.err($$select pg_temp.finish_principal('d4.request')$$),
 'account_deletion_commerce_d4_required','S10 rechecks commerce after S6');
select is(atum_private.account_deletion_operator_commerce_decide(
 current_setting('d4.request')::uuid,'ops.d4.test')->>'revision','2','redecision after S6 starts a new revision');
select is(pg_temp.err($$select pg_temp.refund('apple:production:58310002','apple_refunded',repeat('1',64))$$),
 'account_deletion_commerce_refund_unverified','the old digest and operation cannot certify a new cycle');
select is(pg_temp.refund('apple:production:58310002','refund_not_requested',repeat('7',64))->>'state','ready',
 'the restored value gets a fresh disposition');
select is(jsonb_array_length(pg_temp.close('d4.request',repeat('f',64))->'expiries'),2,
 'closure retains the old expiry and records the reinstated amount separately');
select is(pg_temp.finish_principal('d4.request'),'done','S10 succeeds on a fresh receipt after redecision');
select ok(exists(select 1 from atum_private.account_deletion_commerce_refunds
  where request=current_setting('d4.request')::uuid and revision=1 and outcome='apple_refunded'
    and apple_settlement->>'receipt' is not null),'the superseded Apple adjustment receipt remains retained');
-- A partial refund arriving before the decision stays on the Apple source.
-- A partial refund after the decision needs evidence for the 90-Proton remainder.
select set_config('d4.partial',atum.matrix_resolve_principal_named(
 'https://d4.test','D4PARTIAL583','D4 Partial')->>'principal',true);
select pg_temp.apple_credit('d4.partial','58330001',100,interval '2 days');
select pg_temp.apple_credit('d4.partial','58330002',100,interval '1 day');
select pg_temp.apple_event('58330001','REFUND',clock_timestamp(),10000);
select pg_temp.accept('d4.partial','d4.request','D4PARTIAL583');
select pg_temp.legacy_absent('d4.partial','d4.request');
select pg_temp.step('d4.request','start',null);
select ok((select d#>>'{decision,otherPaidUnspentMicroProtons}'='0'
  and d#>>'{decision,appleUnspentMicroProtons}'='190'
  from (select atum_private.account_deletion_operator_commerce_decide(
    current_setting('d4.request')::uuid,'ops.d4.test') d) x),'pre-decision partial refund remains attributed to Apple');
select pg_temp.apple_event('58330002','REFUND',clock_timestamp(),10000);
select is(pg_temp.err($$select pg_temp.refund('apple:production:58330002','apple_refunded',repeat('1',64))$$),
 'account_deletion_commerce_refund_unverified','a 10-Proton debit cannot certify a 100-Proton line as refunded');
select is(pg_temp.err($$select pg_temp.close('d4.request',repeat('f',64))$$),
 'account_deletion_commerce_refund_pending','an undisposed partial remainder cannot expire');
select pg_temp.refund('apple:production:58330001','refund_not_requested',repeat('5',64));
select is(pg_temp.refund('apple:production:58330002','apple_refund_declined',repeat('6',64))->>'state','ready',
 'a partial settlement can close after an explicit remainder disposition');
select ok(exists(select 1 from atum_private.account_deletion_commerce_refunds
 where request=current_setting('d4.request')::uuid and transaction_id='58330002'
   and settled_micro_protons=10 and unspent_micro_protons-settled_micro_protons=90
   and apple_settlement->>'receipt' is not null),'partial receipt and exact declined remainder are recorded');
select is(pg_temp.close('d4.request',repeat('f',64))#>>'{expiries,0,paidMicroProtons}','180',
 'only the explicitly disposed Apple remainder expires');
select pg_temp.step('d4.request','verified','commerce_closeout_verified');
select atum_private.account_deletion_operator_legacy(
 current_setting('d4.request')::uuid,'ops.d4.test',null,null);
select pg_temp.principal_ready('d4.request');
select is(pg_temp.finish_principal('d4.request'),'done','S10 finalizes the partial-refund disposition');
select pg_temp.apple_event('58330002','REFUND_REVERSED',clock_timestamp()+interval '2 seconds');
select ok((ledger._balances(current_setting('d4.partial')::uuid)->>'paid')::bigint=0
  and exists(select 1 from atum_private.apple_transactions where environment='production'
    and transaction_id='58330002' and refund_paid_micro_protons=10),
 'a reversal after S10 cannot restore a paid amount even for a transaction without an account token');

-- Debt: a fully spent Apple credit refunded after use leaves a retained debt.
select set_config('d4.debtor',atum.matrix_resolve_principal_named('https://d4.test','D4DEBT583','D4 Debtor')->>'principal',true);
select pg_temp.apple_credit('d4.debtor','58320001',100,interval '3 days');
select ledger.charge(current_setting('d4.debtor')::uuid,100,'agent_hire','d4-debt-583','d4-debt-583');
select pg_temp.apple_refund('58320001');
select is((ledger._balances(current_setting('d4.debtor')::uuid)->>'paid')::bigint,-100::bigint,'the refund leaves Apple debt');
select pg_temp.accept('d4.debtor','d4.debt_request','D4DEBT583');
select pg_temp.legacy_absent('d4.debtor','d4.debt_request');
select pg_temp.step('d4.debt_request','start',null);
select ok((select c->>'state'='ready' and jsonb_array_length(c->'refunds')=0
  and (c#>>'{decision,refundEligible}')::boolean=false
 from (select atum_private.account_deletion_operator_commerce_decide(current_setting('d4.debt_request')::uuid,
   'ops.d4.test') c) x),'a debt wallet has no refund line');
select ok((select c->>'walletDisposition'='debt_retained' and (c->>'retainedDebtMicroProtons')::bigint=100
  and jsonb_array_length(c->'expiries')=0
 from (select atum_private.account_deletion_operator_commerce_close(current_setting('d4.debt_request')::uuid,
   'ops.d4.test',repeat('d',64)) c) x),'closure retains the debt as accounting evidence');
select is(pg_temp.step('d4.debt_request','verified','commerce_closeout_verified'),'done',
 'S6 completes for a debt wallet');

-- Gate: once a request has a D4 decision (switch on), only the closed receipt
-- completes S6. The 0573 empty proof and a null note never slip through.
select set_config('d4.empty',atum.matrix_resolve_principal_named('https://d4.test','D4EMPTY583','D4 Empty')->>'principal',true);
select pg_temp.accept('d4.empty','d4.empty_request','D4EMPTY583');
select pg_temp.legacy_absent('d4.empty','d4.empty_request');
select pg_temp.step('d4.empty_request','start',null);
select is(atum_private.account_deletion_operator_commerce_decide(current_setting('d4.empty_request')::uuid,
 'ops.d4.test')->>'state','ready','an empty wallet is decided ready');
select is(pg_temp.err($$select pg_temp.step('d4.empty_request','verified','commerce_empty_verified')$$),
 'account_deletion_commerce_d4_required','with a decision and no closed receipt the empty proof is refused');
select is(pg_temp.err($$select pg_temp.step('d4.empty_request','verified',null)$$),
 'account_deletion_commerce_d4_required','a null note is refused before the receipt is closed');
select is(atum_private.account_deletion_operator_commerce_close(current_setting('d4.empty_request')::uuid,
 'ops.d4.test',repeat('9',64))->>'walletDisposition','zero','an empty wallet closes with nothing to expire');
select is(pg_temp.err($$select pg_temp.step('d4.empty_request','verified',null)$$),
 'account_deletion_commerce_d4_required','a null note is refused even with a closed receipt');
select is(atum_private.account_deletion_commerce_closeout_verified(current_setting('d4.empty_request')::uuid,
 current_setting('d4.empty')::uuid,null),false,'the receipt proof is false, never null, for a null note');
select is(pg_temp.err($$select pg_temp.step('d4.empty_request','verified','commerce_empty_verified')$$),
 'account_deletion_commerce_d4_required','the empty proof does not bypass a decided request');
-- Switch off: exactly 0573, whatever D4 rows exist.
update atum_private.account_deletion_commerce_settings set closeout_enabled=false;
select is(pg_temp.err($$select pg_temp.step('d4.empty_request','verified','commerce_closeout_verified')$$),
 'account_deletion_commerce_d4_required','with the switch off the receipt note is refused as in 0573');
select is(pg_temp.err($$select pg_temp.step('d4.empty_request','verified',null)$$),
 'account_deletion_commerce_d4_required','with the switch off a null note is refused as in 0573');
select is(pg_temp.step('d4.empty_request','verified','commerce_empty_verified'),'done',
 'with the switch off the 0573 empty proof completes S6 for an empty account');
update atum_private.account_deletion_commerce_settings set closeout_enabled=true;

-- Exact payOS receipts and linked 0106 purchase history on both lineages.
select set_config('d4.payos',atum.matrix_resolve_principal_named(
 'https://d4.test','D4PAYOS583','D4 PayOS')->>'principal',true);
select set_config('d4.order',gen_random_uuid()::text,true);
insert into atum_private.matrix_proton_topup_orders(
 id,owner,idempotency_key,pack_id,amount_vnd,paid_micro_protons,bonus_micro_protons,
 order_code,checkout_origin,status,provider_id)
 values(current_setting('d4.order')::uuid,current_setting('d4.payos')::uuid,gen_random_uuid(),
 'protons-100k',95000,95000000000,5000000000,9583000001,'https://d4.test','pending','d4-payos-authority');
select atum.matrix_proton_topup_record_payment(9583000001,'d4-payos-authority',95000,'paid',null);
select set_config('d4.auth',gen_random_uuid()::text,true);
select set_config('d4.membership',gen_random_uuid()::text,true);
insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
 values(current_setting('d4.auth')::uuid,'00000000-0000-0000-0000-000000000000',
 'authenticated','authenticated','d4-finance@example.test',now(),'{}','{}');
insert into atum.account_memberships(id,user_id,email_verified,status)
 values(current_setting('d4.membership')::uuid,current_setting('d4.auth')::uuid,true,'active');
insert into atum_private.account_deletion_legacy_identity_links(issuer,subject,auth_user)
 values('https://d4.test','D4PAYOS583',current_setting('d4.auth')::uuid);
insert into atum_private.proton_orders(user_id,idempotency_key,package_id,amount_vnd,paid_protons,bonus_protons,
 order_code,status,checkout_origin,terms_version)
 values(current_setting('d4.auth')::uuid,gen_random_uuid(),'protons-100k',95000,95000,5000,
 9583000002,'pending','https://d4.test','d4-fixture');
select atum.record_proton_payment(9583000002,'d4-legacy-payos',95000,'paid','https://pay.payos.vn/web/d4-legacy-payos');
-- A legacy wallet with every kind of 0109/0115 child evidence. The hold needs
-- no live reservation. Rows inserted in this transaction are always rechecked
-- by Postgres when the cascade updates them, so drop only the fixture FK to the
-- reservation (rolled back with the test); the wallet FK stays.
alter table atum_private.proton_usage_holds drop constraint proton_usage_holds_reservation_id_fkey;
insert into atum_private.proton_trial_grants(user_id,amount_protons,subsidy_microcredits)
 values(current_setting('d4.auth')::uuid,10000,1);
insert into atum_private.proton_reward_events(user_id,reward_kind,provider,subject_fingerprint,amount_protons)
 values(current_setting('d4.auth')::uuid,'email','google',decode(repeat('ab',32),'hex'),3000);
select set_config('d4.reservation',gen_random_uuid()::text,true);
insert into atum_private.proton_usage_holds(reservation_id,user_id,usd_vnd_rate,markup_bps,pricing_version,held_protons)
 values(current_setting('d4.reservation')::uuid,current_setting('d4.auth')::uuid,27000,15000,1,0);
insert into atum_private.proton_spend_events(reservation_id,user_id,actual_microcredits,charge_protons,
 shortfall_protons,source)
 values(current_setting('d4.reservation')::uuid,current_setting('d4.auth')::uuid,1,1,0,'settled');
insert into atum_private.proton_spend_refunds(reservation_id,user_id,amount_protons,reason)
 values(current_setting('d4.reservation')::uuid,current_setting('d4.auth')::uuid,1,'d4 fixture refund');
select is((select count(*) from pg_constraint where contype='f'
  and confrelid='atum_private.proton_wallets'::regclass and confupdtype<>'c'),0::bigint,
 'every foreign key to a legacy wallet cascades a key change');
select pg_temp.accept('d4.payos','d4.request','D4PAYOS583');
set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(current_setting('d4.request')::uuid,current_setting('d4.payos')::uuid,
 current_setting('d4.auth')::uuid,current_setting('d4.membership')::uuid,repeat('a',64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(current_setting('d4.request')::uuid,'ops.d4.test',
 current_setting('d4.auth')::uuid,current_setting('d4.membership')::uuid);
reset session authorization;
select pg_temp.step('d4.request','start',null);
select is(pg_temp.err($$select atum_private.account_deletion_operator_commerce_decide(
 current_setting('d4.request')::uuid,'ops.d4.test')$$),'account_deletion_commerce_unresolved',
 'a linked legacy wallet with unspent balance blocks closeout');
update atum_private.proton_wallets set balance_protons=0 where user_id=current_setting('d4.auth')::uuid;
select is(atum_private.account_deletion_operator_commerce_decide(
 current_setting('d4.request')::uuid,'ops.d4.test')#>>'{refunds,0,orderId}',current_setting('d4.order'),
 'payOS decision names the funded order');
select is(atum_private.account_deletion_commerce_json(current_setting('d4.request')::uuid)#>>'{refunds,0,orderCode}',
 '9583000001','the exact order code is available to the support refund RPC');
select is(pg_temp.err($$select pg_temp.refund('payos:'||current_setting('d4.order'),'support_refunded',repeat('4',64))$$),
 'account_deletion_commerce_refund_unverified','an operator digest alone cannot certify an exact order');
select atum.operator_topup_refund(9583000001,'uncredited','d4-duplicate-583','ops.d4.test',95000,'D4-INCOMING',true);
select atum.operator_topup_refund_transferred('d4-duplicate-583','D4-DUPLICATE-OUT','ops.d4.test');
select is(atum.operator_topup_refund(null,'uncredited','d4-duplicate-retry-583',
 'ops.d4.test',95000,'d4.incoming',true)->>'refusal','refund_already_recorded',
 'the same incoming payment cannot be registered again without the order');
select is(pg_temp.err($$select pg_temp.refund('payos:'||current_setting('d4.order'),'support_refunded',repeat('4',64))$$),
 'account_deletion_commerce_refund_unverified','a transferred duplicate-payment refund does not settle the paid line');
select is(atum.operator_topup_refund(9583000001,'unused','d4-credited-583','ops.d4.test',null,null,true)
 #>>'{refund,state}','awaiting_transfer','the ordinary refund path records an exact payOS clawback');
select is((ledger._balances(current_setting('d4.payos')::uuid)->>'paid')::bigint,0::bigint,
 'the ledger paid balance is already zero while the bank transfer is outstanding');
select is(pg_temp.err($$select pg_temp.refund('payos:'||current_setting('d4.order'),'support_refunded',repeat('4',64))$$),
 'account_deletion_commerce_refund_unverified','an awaiting-transfer clawback cannot certify the refund');
select is(pg_temp.err($$select ledger.reverse(
 (select payos_topup from atum_private.account_deletion_commerce_refunds
   where request=current_setting('d4.request')::uuid and source='payos'),
 'fixture second debit','ops.d4.test','d4-second-debit-583')$$),
 'ledger_not_reversible','a paid order cannot be debited again through generic reversal after the clawback');
select is(pg_temp.err($$select atum.operator_topup_refund_transferred(
 'd4-credited-583','D4-DUPLICATE-OUT','ops.d4.test')$$),
 'refund_bank_reference_used','support cannot reuse an outgoing transfer for two refunds');
select atum.operator_topup_refund_transferred('d4-credited-583','D4-CREDITED-OUT','ops.d4.test');
select is(pg_temp.refund('payos:'||current_setting('d4.order'),'support_refunded',repeat('4',64))->>'state','ready',
 'the exact transferred refund resolves the paid order');
select ok(exists(select 1 from atum_private.account_deletion_commerce_refunds f
 join atum_private.matrix_proton_topup_refunds r on r.id=f.payos_refund and r.order_id=f.payos_order
 join ledger.operations op on op.id=r.paid_claw_back and op.reference=f.payos_topup::text
 where f.request=current_setting('d4.request')::uuid and r.request_id='d4-credited-583'),
 'the disposition retains the exact payOS order, clawback and transfer receipt');
select pg_temp.close('d4.request',repeat('8',64));
select is(pg_temp.step('d4.request','verified','commerce_closeout_verified'),'done',
 'S6 closes after the payOS transfer and the spent legacy wallet check');
select pg_temp.principal_ready('d4.request');
select ok(exists(select 1 from auth.users where id=current_setting('d4.auth')::uuid),
 'D4 S6 does not remove the verified Auth link early');
select is(pg_temp.finish_principal('d4.request'),'done','a previously funded linked legacy account completes real S10');
select ok(not exists(select 1 from auth.users where id=current_setting('d4.auth')::uuid)
 and not exists(select 1 from atum_private.proton_wallets where user_id=current_setting('d4.auth')::uuid)
 and not exists(select 1 from atum_private.proton_ledger where user_id=current_setting('d4.auth')::uuid)
 and exists(select 1 from atum_private.proton_orders o join atum_private.proton_ledger l on l.order_id=o.id
  join atum_private.proton_wallets w on w.user_id=l.user_id and w.user_id=o.user_id
  where o.order_code=9583000002 and o.status='paid' and o.amount_vnd=95000 and o.provider_id='d4-legacy-payos'
    and l.paid_protons=95000 and l.bonus_protons=5000 and w.funded and w.balance_protons=0
    and w.deletion_detached and o.deletion_detached and w.auth_user_id is null and o.auth_user_id is null),
 'S10 removes Auth and preserves the exact purchase facts and ledger joins under an opaque key');
select is(pg_temp.err($$update atum_private.proton_ledger set paid_protons=1 where order_id=
 (select id from atum_private.proton_orders where order_code=9583000002)$$),
 'action_evidence_is_append_only','detached purchase evidence remains append-only');

select is((select count(*) from (
   select user_id from atum_private.proton_trial_grants union all select user_id from atum_private.proton_usage_holds
   union all select user_id from atum_private.proton_spend_events union all select user_id from atum_private.proton_spend_refunds
   union all select user_id from atum_private.proton_reward_events) x
  join atum_private.proton_wallets w on w.user_id=x.user_id and w.deletion_detached),5::bigint,
 'S10 rekeys the trial grant, hold, spend, refund and reward rows with the detached wallet');
select ok(not exists(select 1 from atum_private.proton_trial_grants where user_id=current_setting('d4.auth')::uuid),
 'no child row keeps the legacy Auth key');
select is(pg_temp.err($$update atum_private.proton_spend_refunds set reason='tampered fixture refund'$$),
 'action_evidence_is_append_only','detached spend evidence stays append-only');
select is(pg_temp.err($$delete from atum_private.proton_trial_grants$$),
 'action_evidence_is_append_only','detached trial evidence cannot be deleted');
select is(pg_temp.err($$update atum_private.proton_usage_holds set usd_vnd_rate=1$$),
 'proton_price_snapshot_immutable','the hold price snapshot stays immutable');
select is(pg_temp.err($$update atum_private.proton_reward_events set user_id=gen_random_uuid()$$),
 'action_evidence_is_append_only','a direct re-key of reward evidence is refused');

-- A decision allocated the whole order; the paid balance then falls below it.
-- Support must refuse before any ledger effect, and a refresh must be possible.
select set_config('d4.stale',atum.matrix_resolve_principal_named('https://d4.test','D4STALE583','D4 Stale')->>'principal',true);
select set_config('d4.stale_order',gen_random_uuid()::text,true);
insert into atum_private.matrix_proton_topup_orders(
 id,owner,idempotency_key,pack_id,amount_vnd,paid_micro_protons,bonus_micro_protons,
 order_code,checkout_origin,status,provider_id)
 values(current_setting('d4.stale_order')::uuid,current_setting('d4.stale')::uuid,gen_random_uuid(),
 'protons-100k',95000,95000000000,5000000000,9583000003,'https://d4.test','pending','d4-stale-authority');
select atum.matrix_proton_topup_record_payment(9583000003,'d4-stale-authority',95000,'paid',null);
select pg_temp.accept('d4.stale','d4.stale_request','D4STALE583');
select pg_temp.legacy_absent('d4.stale','d4.stale_request');
select pg_temp.step('d4.stale_request','start',null);
select is(atum_private.account_deletion_operator_commerce_decide(current_setting('d4.stale_request')::uuid,
 'ops.d4.test')#>>'{refunds,0,unspentMicroProtons}','95000000000','the decision allocates the whole paid order');
select ledger.charge(current_setting('d4.stale')::uuid,50000000000,'usage_email','d4-stale-spend-583','d4-stale-spend-583');
select is(atum.operator_topup_refund(9583000003,'unused','d4-stale-583','ops.d4.test',null,null,true)->>'refusal',
 'refund_decision_stale','support refuses a refund the decision line can no longer match');
select is((select count(*) from atum_private.matrix_proton_topup_refunds
  where order_id=current_setting('d4.stale_order')::uuid),0::bigint,'the refused refund left no row and no ledger debit');
select is(atum_private.account_deletion_operator_commerce_decide(current_setting('d4.stale_request')::uuid,
 'ops.d4.test')->>'revision','2','a shrunk allocation lets the operator refresh the decision');
select is(atum_private.account_deletion_commerce_json(current_setting('d4.stale_request')::uuid)
 #>>'{refunds,0,unspentMicroProtons}','50000000000','the refreshed line matches the current paid balance');
select is(atum.operator_topup_refund(9583000003,'unused','d4-stale-583','ops.d4.test',null,null,true)
 #>>'{refund,state}','awaiting_transfer','the refreshed amount refunds in full');
select atum.operator_topup_refund_transferred('d4-stale-583','D4-STALE-OUT','ops.d4.test');
select is(atum_private.account_deletion_operator_commerce_refund(current_setting('d4.stale_request')::uuid,
 'ops.d4.test','payos:'||current_setting('d4.stale_order'),'support_refunded',repeat('5',64))->>'state','ready',
 'the full refund resolves the refreshed line');
-- Re-attestation after a refresh clears the earlier legacy digest.
select is(pg_temp.close('d4.stale_request',repeat('b',64))->>'state','closed','the first closeout records its digest');
insert into atum_private.matrix_proton_topup_orders(owner,idempotency_key,pack_id,amount_vnd,paid_micro_protons,
 bonus_micro_protons,order_code,checkout_origin,status)
 values(current_setting('d4.stale')::uuid,gen_random_uuid(),'protons-100k',95000,95000000000,5000000000,
 9583000004,'https://d4.test','cancelled');
select is(atum_private.account_deletion_operator_commerce_decide(current_setting('d4.stale_request')::uuid,
 'ops.d4.test')->>'revision','3','a changed order basis refreshes a closed decision');
select is(pg_temp.close('d4.stale_request',repeat('c',64))->>'state','closed',
 'a fresh attestation after the refresh is accepted, not a closeout conflict');

select ok(has_function_privilege('account_deletion_operator',
   'atum_private.account_deletion_operator_commerce_close(uuid,text,text)','execute')
  and not has_function_privilege('account_deletion_runner',
   'atum_private.account_deletion_operator_commerce_close(uuid,text,text)','execute')
  and not has_function_privilege('service_role',
   'atum_private.account_deletion_operator_commerce_decide(uuid,text)','execute')
  and not has_table_privilege('account_deletion_operator','atum_private.account_deletion_commerce_settings','update'),
 'only the operator role runs the closeout and nobody but the owner flips the switch');
select ok(exists(select 1 from atum_private.apple_checkout_settings
  where environment='production' and apple_checkout_enabled = (not exists(
    select 1 from pg_constraint
    where conrelid='atum_private.apple_checkout_settings'::regclass and contype='c'
      and pg_get_expr(conbin,conrelid)='((environment = ''sandbox''::text) OR (NOT apple_checkout_enabled))'
  ))),'Production Apple checkout matches the schema gate (closed pre-0624, open post-0624), not changed by 0587');
select * from finish();
rollback;
