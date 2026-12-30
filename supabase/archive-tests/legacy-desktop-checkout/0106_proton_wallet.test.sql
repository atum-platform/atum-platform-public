-- ARCHIVED (legacy desktop checkout, retired by 0191). Historical only: it cannot run
-- against a database at or after 0191, where checkout cannot be enabled and the legacy
-- order functions are revoked. See README.md in this directory.
begin;
create extension if not exists pgtap with schema extensions;
select plan(39);

select has_table('atum_private', 'proton_wallets', 'wallet balances are private');
select has_table('atum_private', 'proton_orders', 'order snapshots are private');
select has_table('atum_private', 'proton_ledger', 'settlement evidence is private');
select ok(
  not has_table_privilege('service_role', 'atum_private.proton_wallets', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.proton_orders', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.proton_ledger', 'SELECT'),
  'service callers cannot read private wallet tables directly'
);
select ok(
  has_function_privilege('service_role', 'atum.desktop_proton_wallet(uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.desktop_create_proton_order(uuid,text,uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.claim_proton_order_creation(uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.record_proton_payment(bigint,text,bigint,text,text)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.desktop_proton_wallet(uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.record_proton_payment(bigint,text,bigint,text,text)', 'EXECUTE'),
  'wallet RPCs are service-only'
);
select is((select checkout_enabled from atum_private.proton_commercial_settings), false,
  'checkout is disabled by default');
select is((select terms_version from atum_private.proton_commercial_settings), null::text,
  'checkout starts without terms');
select is((select checkout_origin from atum_private.proton_commercial_settings), null::text,
  'checkout starts without an origin');
select throws_ok(
  $$update atum_private.proton_commercial_settings
      set checkout_enabled=true, spending_ready=true$$,
  '23514', NULL, 'checkout cannot be enabled without terms and an origin'
);

insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
  raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('10400000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','proton-owner@example.test','',now(),'{}','{}',now(),now()),
('10400000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated','proton-other@example.test','',now(),'{}','{}',now(),now());
insert into atum.account_memberships(user_id,status,email_verified)
values ('10400000-0000-4000-8000-000000000001','active',true),
  ('10400000-0000-4000-8000-000000000002','active',true);

select throws_ok(
  $$select atum.desktop_create_proton_order('10400000-0000-4000-8000-000000000001',
      'protons-100k','10400000-0000-4000-8000-000000000101')$$,
  '55000', 'checkout_unavailable', 'disabled checkout rejects even an eligible owner'
);
update atum_private.proton_commercial_settings
  set checkout_enabled=true, spending_enabled=true, spending_ready=true, terms_version='terms-v1', checkout_origin='https://checkout.atum.test';

select is((atum.desktop_create_proton_order('10400000-0000-4000-8000-000000000001',
  'protons-100k','10400000-0000-4000-8000-000000000101'))->>'status', 'creating',
  'an eligible owner creates a server-priced order');
select is((select amount_vnd from atum_private.proton_orders
  where idempotency_key='10400000-0000-4000-8000-000000000101'), 95000::bigint,
  'the order snapshots the package amount');
update atum_private.proton_packages set amount_vnd=96000, paid_protons=96000, bonus_protons=4000
  where id='protons-100k';
select is((select paid_protons + bonus_protons from atum_private.proton_orders
  where idempotency_key='10400000-0000-4000-8000-000000000101'), 100000::bigint,
  'a later catalog change cannot alter the existing order snapshot');
update atum_private.proton_packages set amount_vnd=95000, paid_protons=95000, bonus_protons=5000
  where id='protons-100k';
select is(
  (atum.desktop_create_proton_order('10400000-0000-4000-8000-000000000001',
    'protons-100k','10400000-0000-4000-8000-000000000101'))->>'id',
  (select id::text from atum_private.proton_orders where idempotency_key='10400000-0000-4000-8000-000000000101'),
  'same owner/key/package returns the original order'
);
select throws_ok(
  $$select atum.desktop_create_proton_order('10400000-0000-4000-8000-000000000001',
      'protons-500k','10400000-0000-4000-8000-000000000101')$$,
  '22023', 'idempotency_conflict', 'one idempotency key cannot select another package'
);
select throws_ok(
  $$select atum.desktop_create_proton_order('10400000-0000-4000-8000-000000000001',
      'protons-100k','10400000-0000-4000-8000-000000000102')$$,
  '55000', 'order_pending', 'one owner cannot create a second unresolved order'
);
select is((atum.claim_proton_order_creation((select id from atum_private.proton_orders
  where idempotency_key='10400000-0000-4000-8000-000000000101')))->>'claimed', 'true',
  'the first provider creation attempt is claimed');
select is((atum.claim_proton_order_creation((select id from atum_private.proton_orders
  where idempotency_key='10400000-0000-4000-8000-000000000101')))->>'claimed', 'false',
  'creation is claimed exactly once');
select throws_ok(
  $$select atum.desktop_proton_order('10400000-0000-4000-8000-000000000002',
      (select id from atum_private.proton_orders where idempotency_key='10400000-0000-4000-8000-000000000101'))$$,
  'P0002', 'not_found', 'another owner cannot read an order'
);
select is((atum.record_proton_payment((select order_code from atum_private.proton_orders
  where idempotency_key='10400000-0000-4000-8000-000000000101'), 'payos-one', 95000, 'pending',
  'https://pay.payos.vn/web/payos-one'))->>'status', 'pending', 'payment pending does not settle an order');
select is((atum.desktop_proton_wallet('10400000-0000-4000-8000-000000000001'))->>'funded', 'false',
  'pending payment does not fund the wallet');
select is((atum.desktop_proton_wallet('10400000-0000-4000-8000-000000000001'))->>'balance_protons', '10000',
  'pending payment leaves only the one-time signup trial');
select is((atum.record_proton_payment((select order_code from atum_private.proton_orders
  where idempotency_key='10400000-0000-4000-8000-000000000101'), 'payos-one', 95000, 'paid',
  'https://pay.payos.vn/web/payos-one'))->>'status', 'paid', 'verified paid evidence settles the order');
select is((atum.desktop_proton_wallet('10400000-0000-4000-8000-000000000001'))->>'funded', 'true',
  'only settled payment funds the wallet');
select is((atum.desktop_proton_wallet('10400000-0000-4000-8000-000000000001'))->>'balance_protons', '110000',
  'settlement adds paid and bonus Protons to the trial');
select is((select count(*) from atum_private.proton_ledger), 1::bigint,
  'settlement creates one ledger entry');
select is((atum.record_proton_payment((select order_code from atum_private.proton_orders
  where idempotency_key='10400000-0000-4000-8000-000000000101'), 'payos-one', 95000, 'paid',
  'https://pay.payos.vn/web/payos-one'))->>'status', 'paid', 'duplicate paid delivery is idempotent');
select is((select count(*) from atum_private.proton_ledger), 1::bigint,
  'duplicate paid delivery cannot append another credit');
select is((atum.record_proton_payment((select order_code from atum_private.proton_orders
  where idempotency_key='10400000-0000-4000-8000-000000000101'), 'payos-one', 95000, 'pending',
  'https://pay.payos.vn/web/payos-one'))->>'status', 'paid', 'out-of-order pending cannot downgrade payment');
select is((atum.desktop_proton_wallet('10400000-0000-4000-8000-000000000001'))->>'balance_protons', '110000',
  'out-of-order payment delivery cannot change the credit');
select throws_ok(
  $$update atum_private.proton_ledger set paid_protons=1$$,
  '22023', 'action_evidence_is_append_only', 'ledger evidence is append-only'
);

select is((atum.desktop_create_proton_order('10400000-0000-4000-8000-000000000001',
  'protons-100k','10400000-0000-4000-8000-000000000103'))->>'status', 'creating',
  'a paid order no longer blocks a new checkout');
select throws_ok(
  $$select atum.record_proton_payment((select order_code from atum_private.proton_orders
      where idempotency_key='10400000-0000-4000-8000-000000000103'), 'payos-two', 94999, 'paid',
      'https://pay.payos.vn/web/payos-two')$$,
  '22023', 'payment_mismatch', 'a provider amount mismatch cannot credit an order'
);
select is((atum.desktop_proton_wallet('10400000-0000-4000-8000-000000000001'))->>'balance_protons', '110000',
  'amount mismatch leaves the wallet unchanged');
select is((select status from atum_private.proton_orders
  where idempotency_key='10400000-0000-4000-8000-000000000103'), 'creating',
  'amount mismatch leaves the order unresolved for reconciliation');
select is((atum.record_proton_payment((select order_code from atum_private.proton_orders
  where idempotency_key='10400000-0000-4000-8000-000000000103'), 'payos-two', 95000, 'pending',
  'https://pay.payos.vn/web/payos-two'))->>'status', 'pending', 'a verified pending provider identity is remembered');
select throws_ok(
  $$select atum.record_proton_payment((select order_code from atum_private.proton_orders
      where idempotency_key='10400000-0000-4000-8000-000000000103'), 'payos-other', 95000, 'paid',
      'https://pay.payos.vn/web/payos-other')$$,
  '22023', 'payment_mismatch', 'provider identity mismatch cannot credit an order'
);
select is((atum.desktop_proton_wallet('10400000-0000-4000-8000-000000000001'))->>'balance_protons', '110000',
  'provider mismatch leaves the wallet unchanged');
select is((select count(*) from atum_private.proton_ledger), 1::bigint,
  'provider mismatch cannot append another ledger credit');

select * from finish();
rollback;
