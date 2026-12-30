-- Synthetic production-shaped rows only; never enable production checkout.
do $$
declare person uuid; company_id uuid; paid jsonb; bonus jsonb; token uuid;
begin
 select created_by,principal into person,company_id from atum_private.company_workspaces where issuer='https://fp-upgrade.test';
 paid:=ledger.topup_apple(person,95000000000,'apple-production:443001','o0-apple-paid');
 bonus:=ledger.grant_promo(person,5000000000,'apple-production:443001','o0-apple-bonus');
 insert into atum_private.apple_transactions(environment,transaction_id,owner,state,paid_micro_protons,bonus_micro_protons,paid_operation,bonus_operation)
 values('production','443001',person,'credited',95000000000,5000000000,(paid->>'operation')::uuid,(bonus->>'operation')::uuid);
 insert into atum_private.apple_transactions(environment,transaction_id,owner,state)
 values('production','443002',person,'revoked'),('sandbox','443003',person,'needs_support');
 insert into atum_private.apple_account_tokens(environment,owner,tombstoned_at) values('production',null,now());
 perform atum_private.operator_apple_sandbox_allowlist(person,'fixture','owner-model O0 synthetic');
 token:=(atum.apple_account_token(person,'sandbox')->>'appAccountToken')::uuid;
 perform atum.apple_record_transaction_v12('production','sandbox',person,jsonb_build_object(
 'transactionId','443004','originalTransactionId','443004','environment','Sandbox','type','Consumable','quantity',1,
 'productId','com.atum.mobile.protons.100k','appAccountToken',token,'purchaseDate',floor(extract(epoch from now())*1000),'storefront','VNM'));
 perform atum_private.operator_apple_sandbox_allowlist(person,'fixture','near lifetime cap',true,100000000001);
 perform atum.company_wallet_fund_from_member(person,company_id,jsonb_build_object('schemaVersion',2,'requestId',gen_random_uuid(),'protons',1));
end $$;
