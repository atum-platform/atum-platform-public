begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok(
  (select relrowsecurity from pg_class where oid='atum_private.matrix_proton_topup_orders'::regclass)
    and not has_table_privilege('service_role','atum_private.matrix_proton_topup_orders','SELECT,INSERT,UPDATE,DELETE')
    and not has_table_privilege('authenticated','atum_private.matrix_proton_topup_orders','SELECT,INSERT,UPDATE,DELETE'),
  'company checkout extends the existing private RLS-fenced order ledger'
);
select ok(
  has_function_privilege('service_role','atum.company_wallet_v2(uuid,uuid)','EXECUTE')
    and has_function_privilege('service_role','atum.company_proton_topup_catalog(uuid,uuid)','EXECUTE')
    and has_function_privilege('service_role','atum.company_proton_topup_owner_authorize(uuid,uuid)','EXECUTE')
    and has_function_privilege('service_role','atum.company_proton_topup_create(uuid,uuid,jsonb,text)','EXECUTE')
    and has_function_privilege('service_role','atum.company_proton_topup_order(uuid,uuid,uuid)','EXECUTE')
    and not has_function_privilege('authenticated','atum.company_wallet_v2(uuid,uuid)','EXECUTE')
    and not has_function_privilege('authenticated','atum.company_proton_topup_owner_authorize(uuid,uuid)','EXECUTE')
    and not has_function_privilege('ledger_service','atum.company_proton_topup_create(uuid,uuid,jsonb,text)','EXECUTE')
    and not has_function_privilege('ledger_operator','atum.company_proton_topup_record_payment(bigint,text,bigint,text,text)','EXECUTE'),
  'human and trusted company checkout entry points keep narrow grants'
);
select ok(
  not has_function_privilege('service_role','atum_private.company_funding_grant_promo(uuid,bigint,text,text)','EXECUTE')
    and not has_function_privilege('ledger_operator','atum_private.company_ledger_accounts_for_credit(uuid)','EXECUTE')
    and not has_function_privilege('public','atum_private.company_proton_topup_envelope(atum_private.matrix_proton_topup_orders)','EXECUTE'),
  'company ledger and provider projections have no ambient execution grant'
);
select ok(
  (to_regclass('atum_private.company_ai_runs') is null
    and to_regprocedure('atum.company_funding_reserve_v2(uuid,bigint,integer)') is null
    and not exists(select 1 from information_schema.columns
      where table_schema='atum' and table_name='cloud_admission_reservations'
        and column_name='company_funding_reservation'))
  or
  (to_regclass('atum_private.company_ai_runs') is not null
    and to_regprocedure('atum.company_funding_reserve_v2(uuid,bigint,integer)') is not null
    and exists(select 1 from information_schema.columns
      where table_schema='atum' and table_name='cloud_admission_reservations'
        and column_name='company_funding_reservation')),
  'Amendment A1 keeps runs, company admission and reserve/check/settle together under 0323'
);

select set_config('c322.owner',atum.matrix_resolve_principal('https://company-wallet-0322.test/','owner')->>'principal',true);
select set_config('c322.admin',atum.matrix_resolve_principal('https://company-wallet-0322.test/','admin')->>'principal',true);
select set_config('c322.member',atum.matrix_resolve_principal('https://company-wallet-0322.test/','member')->>'principal',true);
select set_config('c322.outsider',atum.matrix_resolve_principal('https://company-wallet-0322.test/','outsider')->>'principal',true);
select set_config('c322.company',atum.company_workspace_command(current_setting('c322.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Company wallet 0322'))#>>'{company,id}',true);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at)
values
  (current_setting('c322.company')::uuid,current_setting('c322.admin')::uuid,'admin','active',current_setting('c322.owner')::uuid,clock_timestamp()),
  (current_setting('c322.company')::uuid,current_setting('c322.member')::uuid,'member','active',current_setting('c322.owner')::uuid,clock_timestamp());
update ledger.settings set checkout_open=true where singleton;

select is(atum.company_wallet_v2(current_setting('c322.owner')::uuid,current_setting('c322.company')::uuid),
  jsonb_build_object('schemaVersion',2,'companyId',current_setting('c322.company')::uuid,'unit','micro_proton',
    'balances',jsonb_build_object('paid',0,'earned',0,'promo',0,'held',0,'available',0),
    'checkoutOpen',true,'canTopUp',true,'aiEnabled',true,'policyRevision',1),
  'an untouched company wallet is zero, owner-funded and default-on without inventing money'
);
select is(atum.company_wallet_v2(current_setting('c322.admin')::uuid,current_setting('c322.company')::uuid)->>'canTopUp','false',
  'an administrator may inspect company funds without obtaining checkout authority');
select throws_ok(format('select atum.company_wallet_v2(%L,%L)',current_setting('c322.member'),current_setting('c322.company')),
  'matrix_denied','a member cannot inspect company money');
select throws_ok(format('select atum.company_wallet_v2(%L,%L)',current_setting('c322.outsider'),current_setting('c322.company')),
  'matrix_denied','an outsider cannot inspect company money');
select is(jsonb_array_length(atum.company_proton_topup_catalog(current_setting('c322.admin')::uuid,
  current_setting('c322.company')::uuid)->'packs'),2,'owner and admin catalog reads reuse the two existing Proton packs');
select throws_ok(format('select atum.company_proton_topup_catalog(%L,%L)',current_setting('c322.member'),current_setting('c322.company')),
  'matrix_denied','a member cannot inspect company packs');
select is(atum.company_proton_topup_owner_authorize(current_setting('c322.owner')::uuid,
  current_setting('c322.company')::uuid),true,'the current owner passes the route order-authority preflight');
select throws_ok(format('select atum.company_proton_topup_owner_authorize(%L,%L)',current_setting('c322.admin'),current_setting('c322.company')),
  'matrix_denied','an administrator cannot initiate checkout before ownership transfer');
select throws_ok(format('select atum.company_proton_topup_owner_authorize(%L,%L)',current_setting('c322.member'),current_setting('c322.company')),
  'matrix_denied','an ordinary member cannot create or inspect company orders');
select is(atum.company_proton_topup_catalog(current_setting('c322.owner')::uuid,current_setting('c322.company')::uuid)#>>'{packs,0,amountVnd}',
  '95000','pack cash prices remain VND');
select is(atum.company_proton_topup_catalog(current_setting('c322.owner')::uuid,current_setting('c322.company')::uuid)#>>'{packs,0,protons}',
  '100000','pack balances remain Protons');
select is(atum.company_proton_topup_catalog(current_setting('c322.owner')::uuid,current_setting('c322.company')::uuid)#>>'{packs,0,totalMicroProtons}',
  '100000000000','one Proton remains exactly one million micro-Protons');

select throws_ok(format($q$select atum.company_proton_topup_create(%L,%L,%L::jsonb,%L)$q$,
  current_setting('c322.owner'),current_setting('c322.company'),
  jsonb_build_object('schemaVersion',2,'requestId',gen_random_uuid(),'packId','protons-100k','amountVnd',1)::text,
  'https://checkout.atum.test'),'matrix_invalid','the owner cannot nominate VND price or any fourth input field');
select throws_ok(format($q$select atum.company_proton_topup_create(%L,%L,%L::jsonb,%L)$q$,
  current_setting('c322.member'),current_setting('c322.company'),
  jsonb_build_object('schemaVersion',2,'requestId',gen_random_uuid(),'packId','protons-100k')::text,
  'https://checkout.atum.test'),'matrix_denied','company top-up creation is owner-only');

-- Existing personal orders acquire an immutable human payee shape and remain
-- unreachable through the company provider surface.
select set_config('c322.personal_order',(atum.matrix_proton_topup_create(current_setting('c322.owner')::uuid,
  'protons-100k',gen_random_uuid(),'https://checkout.atum.test')->>'id'),true);
select ok((select payee_kind='human' and owner=payee_principal and owner=purchased_by
  from atum_private.matrix_proton_topup_orders where id=current_setting('c322.personal_order')::uuid),
  'the existing personal create path keeps a human-only payee');
select throws_ok(format('select atum.company_proton_topup_claim_creation(%L)',current_setting('c322.personal_order')),
  'matrix_not_found','the company adapter cannot claim a personal order');

select set_config('c322.request1',gen_random_uuid()::text,true);
create temporary table company_order_one on commit drop as
select atum.company_proton_topup_create(current_setting('c322.owner')::uuid,current_setting('c322.company')::uuid,
  jsonb_build_object('schemaVersion',2,'requestId',current_setting('c322.request1')::uuid,'packId','protons-100k'),
  'https://checkout.atum.test') value;
select set_config('c322.order1',(select value#>>'{order,orderId}' from company_order_one),true);
select set_config('c322.code1',(select value#>>'{adapter,orderCode}' from company_order_one),true);
select is((select value->'order' from company_order_one)->>'state','creating','an owner creates one durable provider-neutral order');
select is(atum.company_proton_topup_create(current_setting('c322.owner')::uuid,current_setting('c322.company')::uuid,
  jsonb_build_object('schemaVersion',2,'requestId',current_setting('c322.request1')::uuid,'packId','protons-100k'),
  'https://checkout.atum.test'),(select value from company_order_one),'an exact owner replay returns the one existing order');
select throws_ok(format($q$select atum.company_proton_topup_create(%L,%L,%L::jsonb,%L)$q$,
  current_setting('c322.owner'),current_setting('c322.company'),
  jsonb_build_object('schemaVersion',2,'requestId',current_setting('c322.request1')::uuid,'packId','protons-500k')::text,
  'https://checkout.atum.test'),'PT409','matrix_request_conflict','a changed pack cannot reuse a company request');
select ok((select owner=current_setting('c322.company')::uuid and payee_kind='company'
    and payee_principal=current_setting('c322.company')::uuid
    and purchased_by=current_setting('c322.owner')::uuid
  from atum_private.matrix_proton_topup_orders where id=current_setting('c322.order1')::uuid),
  'the organization is the payer while the initiating owner is immutable attribution');
select throws_ok(format('select atum.company_proton_topup_order(%L,%L,%L)',current_setting('c322.admin'),
  current_setting('c322.company'),current_setting('c322.order1')),'matrix_denied',
  'an administrator cannot read the billing checkout order');
select throws_ok(format('select atum.company_proton_topup_order(%L,%L,%L)',current_setting('c322.member'),
  current_setting('c322.company'),current_setting('c322.order1')),'matrix_denied',
  'an ordinary member cannot read owner-only company orders');
select throws_ok(format('update atum_private.matrix_proton_topup_orders set purchased_by=%L where id=%L',
  current_setting('c322.admin'),current_setting('c322.order1')),
  'P0001','matrix_topup_payee_immutable','payment updates cannot rewrite company payer attribution');

select is(atum.company_proton_topup_claim_creation(current_setting('c322.order1')::uuid)->>'claimed','true',
  'the trusted adapter receives the existing once-only creation claim');
select is(atum.company_proton_topup_claim_creation(current_setting('c322.order1')::uuid)->>'claimed','false',
  'an exact creation claim retry never authorizes a second provider POST');
select is(atum.company_proton_topup_record_payment(current_setting('c322.code1')::bigint,'company_pay_1',95000,
  'pending','https://pay.payos.vn/web/company_pay_1')#>>'{order,state}','pending',
  'a verified provider snapshot opens the exact trusted checkout URL');
create temporary table paid_one on commit drop as
select atum.company_proton_topup_record_payment(current_setting('c322.code1')::bigint,'company_pay_1',95000,
  'paid','https://pay.payos.vn/web/company_pay_1') value;
select is((select value#>>'{order,state}' from paid_one),'paid','confirmed payment makes the company order paid');
select is((select value#>>'{adapter,lifecycleState}' from paid_one),'paid',
  'the internal company order lifecycle records a paid top-up');
select is((select value#>>'{order,credited}' from paid_one),'true','confirmed payment reports a credited order');
select is(atum.company_proton_topup_record_payment(current_setting('c322.code1')::bigint,'company_pay_1',95000,
  'paid','https://pay.payos.vn/web/company_pay_1'),(select value from paid_one),
  'confirmed payment replay returns the same order without another credit');
select is((select count(*) from ledger.operations where principal=current_setting('c322.company')::uuid
  and kind='topup' and reference='matrix-payos:'||current_setting('c322.code1')),1::bigint,
  'the paid pack creates exactly one company paid-bucket ledger operation');
select is((select count(*) from ledger.operations where principal=current_setting('c322.company')::uuid
  and kind='grant_promo' and reference='matrix-payos:'||current_setting('c322.code1')),1::bigint,
  'the paid pack creates exactly one company promo-bucket ledger operation');
select is(atum.company_wallet_v2(current_setting('c322.owner')::uuid,current_setting('c322.company')::uuid)->'balances',
  jsonb_build_object('paid',95000000000,'earned',0,'promo',5000000000,'held',0,'available',100000000000),
  'wallet v2 exposes gross buckets and exact available Protons from the existing ledger');
select set_config('c322.projection_hold',(ledger._hold(current_setting('c322.company')::uuid,3000000000,
  'usage','company-wallet-projection-0322',atum_private.company_ledger_accounts(current_setting('c322.company')::uuid))->>'hold'),true);
select is(atum.company_wallet_v2(current_setting('c322.owner')::uuid,current_setting('c322.company')::uuid)->'balances',
  jsonb_build_object('paid',95000000000,'earned',0,'promo',5000000000,'held',3000000000,'available',97000000000),
  'wallet projection keeps available = paid + earned + promo - held with a live ledger hold');
select ledger.release(current_setting('c322.projection_hold')::uuid,'company-wallet-projection-release-0322');
select ok(not exists(select 1 from ledger.principal_accounts where principal in
  (current_setting('c322.owner')::uuid,current_setting('c322.admin')::uuid,current_setting('c322.member')::uuid)),
  'company checkout never opens an employee wallet');

create temporary table refund_one on commit drop as
select atum.operator_topup_refund(current_setting('c322.code1')::bigint,'unused','CFUND-REFUND-1',
  'operator.test',null,null,true,null) value;
select is((select value->>'ok' from refund_one),'true','operator refund accepts the paid company order');
select is((select value#>>'{refund,owner}' from refund_one),current_setting('c322.company'),
  'refund authority routes by the stored organization payee');
select is(ledger._balances(current_setting('c322.company')::uuid),
  jsonb_build_object('paid',0,'earned',0,'promo',0,'held',0,'available',0),
  'the existing claw-back ledger removes paid and promo Protons from the company, not its purchaser');
select is(atum.company_proton_topup_order(current_setting('c322.owner')::uuid,current_setting('c322.company')::uuid,
  current_setting('c322.order1')::uuid)#>>'{order,state}','paid',
  'the frozen v2 order keeps its historical paid state while the append-only refund record is authoritative');
select is(atum.company_proton_topup_order(current_setting('c322.owner')::uuid,current_setting('c322.company')::uuid,
  current_setting('c322.order1')::uuid)#>>'{adapter,lifecycleState}','refunded',
  'the internal company lifecycle records the append-only refund explicitly');

-- Owner transfer changes the current owner but keeps the former owner as an
-- active administrator. Checkout authority follows the new owner, while
-- the organization payee and original purchaser remain immutable.
update atum_private.company_workspaces set owner=current_setting('c322.admin')::uuid,generation=generation+1
where principal=current_setting('c322.company')::uuid;
select throws_ok(format('select atum.company_proton_topup_order(%L,%L,%L)',current_setting('c322.owner'),
  current_setting('c322.company'),current_setting('c322.order1')),'matrix_denied',
  'the former owner loses order-read authority after transfer');
select is(atum.company_proton_topup_order(current_setting('c322.admin')::uuid,current_setting('c322.company')::uuid,
  current_setting('c322.order1')::uuid)#>>'{order,orderId}',current_setting('c322.order1'),
  'the new owner reads the company order without changing its payer');
select is((select purchased_by::text from atum_private.matrix_proton_topup_orders
  where id=current_setting('c322.order1')::uuid),current_setting('c322.owner'),
  'owner transfer preserves original purchaser attribution');

-- A failed transfer may be refunded in VND and later confirmed paid without
-- ever crediting Protons. A different admitted order still credits after the
-- company is suspended, because payment reconciliation is financial recovery.
select set_config('c322.request2',gen_random_uuid()::text,true);
create temporary table company_order_two on commit drop as
select atum.company_proton_topup_create(current_setting('c322.admin')::uuid,current_setting('c322.company')::uuid,
  jsonb_build_object('schemaVersion',2,'requestId',current_setting('c322.request2')::uuid,'packId','protons-100k'),
  'https://checkout.atum.test') value;
select set_config('c322.order2',(select value#>>'{order,orderId}' from company_order_two),true);
select set_config('c322.code2',(select value#>>'{adapter,orderCode}' from company_order_two),true);
select atum.company_proton_topup_claim_creation(current_setting('c322.order2')::uuid);
select atum.company_proton_topup_record_payment(current_setting('c322.code2')::bigint,'company_pay_2',95000,
  'expired','https://pay.payos.vn/web/company_pay_2');
select is(atum.company_proton_topup_order(current_setting('c322.admin')::uuid,current_setting('c322.company')::uuid,
  current_setting('c322.order2')::uuid)#>>'{adapter,lifecycleState}','failed',
  'a cancelled or expired provider order has the internal failed lifecycle state');
select is(atum.operator_topup_refund(current_setting('c322.code2')::bigint,'uncredited','CFUND-LATE-1',
  'operator.test',95000,'COMPANYLATE0322',true,null)#>>'{refund,order_status_at_refund}','expired',
  'a settled failed company payment can be recorded as an uncredited VND refund');

select set_config('c322.request3',gen_random_uuid()::text,true);
create temporary table company_order_three on commit drop as
select atum.company_proton_topup_create(current_setting('c322.admin')::uuid,current_setting('c322.company')::uuid,
  jsonb_build_object('schemaVersion',2,'requestId',current_setting('c322.request3')::uuid,'packId','protons-100k'),
  'https://checkout.atum.test') value;
select set_config('c322.order3',(select value#>>'{order,orderId}' from company_order_three),true);
select set_config('c322.code3',(select value#>>'{adapter,orderCode}' from company_order_three),true);
select atum.company_proton_topup_claim_creation(current_setting('c322.order3')::uuid);
update atum.principals set state='suspended' where id=current_setting('c322.company')::uuid;
select is(atum.company_proton_topup_record_payment(current_setting('c322.code3')::bigint,'company_pay_3',95000,
  'paid','https://pay.payos.vn/web/company_pay_3')#>>'{order,credited}','true',
  'an admitted payment reconciles to the company ledger after company suspension');
select throws_ok(format('select ledger.topup(%L,1,%L,%L)',current_setting('c322.owner'),
  'matrix-payos:'||current_setting('c322.code3'),'cross-payee-collision'),
  'P0001','ledger_duplicate_reference','one global payment reference cannot credit a personal payee too');
select is(atum.company_proton_topup_record_payment(current_setting('c322.code2')::bigint,'company_pay_2',95000,
  'paid','https://pay.payos.vn/web/company_pay_2')#>>'{order,credited}','false',
  'a late paid confirmation after failed-payment refund records truth but grants no Protons');
select is(atum.company_proton_topup_record_payment(current_setting('c322.code2')::bigint,'company_pay_2',95000,
  'paid','https://pay.payos.vn/web/company_pay_2')#>>'{order,state}','expired',
  'the frozen order projection never mislabels a refunded late payment as credited');
select is((select count(*) from ledger.operations where principal=current_setting('c322.company')::uuid
  and kind='topup' and reference='matrix-payos:'||current_setting('c322.code2')),0::bigint,
  'late payment after an uncredited refund creates no paid-bucket operation');
select is((select count(*) from ledger.operations where principal=current_setting('c322.company')::uuid
  and kind='topup' and reference='matrix-payos:'||current_setting('c322.code3')),1::bigint,
  'suspension recovery still credits the admitted payment exactly once');
select ok((select bool_and(ok) from ledger.check_invariants() where check_name<>'holds_resolved_within_1h'),
  'company top-up, refund and late-payment recovery preserve ledger invariants');

select * from finish();
rollback;
