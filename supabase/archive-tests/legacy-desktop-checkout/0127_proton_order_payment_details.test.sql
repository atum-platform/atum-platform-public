-- ARCHIVED (legacy desktop checkout, retired by 0191). Historical only: it cannot run
-- against a database at or after 0191, where checkout cannot be enabled and the legacy
-- order functions are revoked. See README.md in this directory.
begin;
create extension if not exists pgtap with schema extensions;
select plan(18);

insert into auth.users(id) values ('11270000-0000-4000-8000-000000000001');
insert into atum.account_memberships(user_id,status,email_verified)
values ('11270000-0000-4000-8000-000000000001','active',true);
update atum_private.proton_commercial_settings
  set checkout_enabled=true, spending_enabled=true, spending_ready=true, terms_version='terms-v1',
    checkout_origin='https://checkout.atum.test';

create temporary table fixture_order on commit drop as
select (atum.desktop_create_proton_order('11270000-0000-4000-8000-000000000001',
  'protons-100k','11270000-0000-4000-8000-000000000101'))->>'id' as id;
grant select on fixture_order to public;

select ok(
  has_function_privilege('service_role',
    'atum.record_proton_payment_details(uuid,bigint,bigint,text,text,text,text,text)','EXECUTE')
  and not has_function_privilege('authenticated',
    'atum.record_proton_payment_details(uuid,bigint,bigint,text,text,text,text,text)','EXECUTE')
  and not has_function_privilege('anon',
    'atum.record_proton_payment_details(uuid,bigint,bigint,text,text,text,text,text)','EXECUTE'),
  'payment details are recorded by service authority only'
);

select throws_ok(
  $$select atum.record_proton_payment_details((select id::uuid from fixture_order),
      (select order_code from atum_private.proton_orders where id=(select id::uuid from fixture_order)),
      95000,'000201fixture','970422','VQRQ00012345','NGUYEN VAN A','CS1234 ATUM')$$,
  '55000','payment_reconciliation_pending','details cannot precede the claimed provider POST'
);

select is((atum.claim_proton_order_creation((select id::uuid from fixture_order)))->>'claimed','true',
  'the provider POST is claimed');

select throws_ok(
  $$select atum.record_proton_payment_details((select id::uuid from fixture_order),
      (select order_code from atum_private.proton_orders where id=(select id::uuid from fixture_order)),
      94999,'000201fixture','970422','VQRQ00012345','NGUYEN VAN A','CS1234 ATUM')$$,
  '22023','payment_mismatch','details for another amount are refused'
);
select throws_ok(
  $$select atum.record_proton_payment_details((select id::uuid from fixture_order),1,
      95000,'000201fixture','970422','VQRQ00012345','NGUYEN VAN A','CS1234 ATUM')$$,
  '22023','payment_mismatch','details for another order code are refused'
);
select throws_ok(
  $$select atum.record_proton_payment_details((select id::uuid from fixture_order),
      (select order_code from atum_private.proton_orders where id=(select id::uuid from fixture_order)),
      95000,'000201fixture','97042','VQRQ00012345','NGUYEN VAN A','CS1234 ATUM')$$,
  '23514',null,'a malformed bank BIN is refused'
);
select throws_ok(
  $$select atum.record_proton_payment_details((select id::uuid from fixture_order),
      (select order_code from atum_private.proton_orders where id=(select id::uuid from fixture_order)),
      95000,'000201fixture','970422','VQRQ00012345',null,'CS1234 ATUM')$$,
  '22023','invalid_payment','partial details are refused'
);

select is(
  (atum.record_proton_payment_details((select id::uuid from fixture_order),
    (select order_code from atum_private.proton_orders where id=(select id::uuid from fixture_order)),
    95000,'000201fixture','970422','VQRQ00012345','NGUYEN VAN A','CS1234 ATUM'))->'payment',
  'null'::jsonb,
  'a still-creating order does not project payment details'
);

select is(
  (atum.record_proton_payment((select order_code from atum_private.proton_orders
    where id=(select id::uuid from fixture_order)),'payos-127',95000,'pending',
    'https://pay.payos.vn/web/payos-127'))->'payment'->>'account_number',
  'VQRQ00012345',
  'a pending order projects the captured transfer details'
);

select is(
  (atum.desktop_proton_order('11270000-0000-4000-8000-000000000001',(select id::uuid from fixture_order)))->'payment',
  jsonb_build_object('qr_code','000201fixture','bank_bin','970422','account_number','VQRQ00012345',
    'account_name','NGUYEN VAN A','description','CS1234 ATUM',
    'expires_at',(select creation_expires_at from atum_private.proton_orders where id=(select id::uuid from fixture_order))),
  'the owner order read carries every QR card line and the PayOS expiry'
);

select is(
  (atum.desktop_proton_wallet('11270000-0000-4000-8000-000000000001'))->'orders'->0->'payment'->>'qr_code',
  '000201fixture',
  'the wallet order list carries the same details'
);

select is(
  (atum.record_proton_payment_details((select id::uuid from fixture_order),
    (select order_code from atum_private.proton_orders where id=(select id::uuid from fixture_order)),
    95000,'000201other','970436','OTHER0000','SOMEONE ELSE','OTHER'))->'payment'->>'account_number',
  'VQRQ00012345',
  'details are write-once; a second answer does not replace the first'
);

select throws_ok(
  $$update atum_private.proton_orders set payment_account_name=null where id=(select id::uuid from fixture_order)$$,
  '23514',null,'stored details stay whole'
);

select is(
  (atum.record_proton_payment((select order_code from atum_private.proton_orders
    where id=(select id::uuid from fixture_order)),'payos-127',95000,'paid',
    'https://pay.payos.vn/web/payos-127'))->'payment',
  'null'::jsonb,
  'a paid order no longer projects a QR'
);
select is((atum.desktop_proton_wallet('11270000-0000-4000-8000-000000000001'))->>'funded','true',
  'settlement is unchanged by the details');
select is(
  (atum.record_proton_payment_details((select id::uuid from fixture_order),
    (select order_code from atum_private.proton_orders where id=(select id::uuid from fixture_order)),
    95000,'000201fixture','970422','VQRQ00012345','NGUYEN VAN A','CS1234 ATUM'))->>'status',
  'paid',
  'late details on a settled order are a no-op'
);

-- An expired or cancelled order never projects the QR it once had.
update atum_private.proton_orders set status='expired',paid_at=null where id=(select id::uuid from fixture_order);
select is(
  (select atum_private.proton_order_projection(o) from atum_private.proton_orders o where o.id=(select id::uuid from fixture_order))->'payment',
  'null'::jsonb,
  'an expired order does not project its QR'
);
update atum_private.proton_orders set status='cancelled' where id=(select id::uuid from fixture_order);
select is(
  (select atum_private.proton_order_projection(o) from atum_private.proton_orders o where o.id=(select id::uuid from fixture_order))->'payment',
  'null'::jsonb,
  'a cancelled order does not project its QR'
);

select * from finish();
rollback;
