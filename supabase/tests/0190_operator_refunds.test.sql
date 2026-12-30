begin;

create extension if not exists pgtap with schema extensions;
select plan(93);

insert into atum.principals (id, kind, state) values
  ('19000000-0000-4000-8000-000000000001', 'human', 'active'),
  ('19000000-0000-4000-8000-000000000002', 'human', 'active'),
  ('19000000-0000-4000-8000-000000000003', 'human', 'active'),
  ('19000000-0000-4000-8000-000000000004', 'human', 'active'),
  ('19000000-0000-4000-8000-000000000005', 'human', 'active'),
  ('19000000-0000-4000-8000-000000000006', 'human', 'active'),
  ('19000000-0000-4000-8000-000000000007', 'human', 'active'),
  ('19000000-0000-4000-8000-000000000008', 'human', 'active');
update ledger.settings set checkout_open = true;

-- A paid 95,000 VND top-up (95,000 purchased + 5,000 bonus Protons) through the real
-- signature-verified payment function; the order code lands in a test setting.
create function pg_temp.paid_topup(p_owner uuid, p_setting text) returns bigint language plpgsql as $$
declare v_code bigint;
begin
  insert into atum_private.matrix_proton_topup_orders
    (owner, idempotency_key, pack_id, amount_vnd, paid_micro_protons, bonus_micro_protons, checkout_origin)
  values (p_owner, gen_random_uuid(), 'protons-100k', 95000, 95000000000, 5000000000, 'https://checkout.atum.test')
  returning order_code into v_code;
  perform atum.matrix_proton_topup_record_payment(v_code, 'refund-test-' || v_code, 95000, 'paid', null);
  perform set_config(p_setting, v_code::text, true);
  return v_code;
end $$;
create function pg_temp.spend(p_owner uuid, p_amount bigint, p_key text) returns void language plpgsql as $$
begin
  perform ledger.settle_usage((ledger.hold(p_owner, p_amount, 'usage', p_key) ->> 'hold')::uuid, p_amount, p_key || ':settle');
end $$;
create function pg_temp.refund(p_setting text, p_category text, p_request text, p_apply boolean) returns jsonb
language sql as $$
  select atum.operator_topup_refund(current_setting(p_setting)::bigint, p_category, p_request,
    'aws:user/refund-test', null, null, p_apply)
$$;

-- ── A whole unused top-up within 14 days ──
select pg_temp.paid_topup('19000000-0000-4000-8000-000000000001', 'test.a');
select is(pg_temp.refund('test.a', 'unused', 'SUP-A-1', false) -> 'plan' -> 'refund_vnd', '95000'::jsonb,
  'a dry run plans 95,000 VND for an untouched 95,000 VND top-up');
select is((ledger.balances('19000000-0000-4000-8000-000000000001') ->> 'available')::bigint, 100000000000::bigint,
  'a dry run moves nothing');
select is(pg_temp.refund('test.a', 'unused', 'SUP-A-1', true) -> 'refund' ->> 'state', 'awaiting_transfer',
  'applying records the refund as awaiting the manual bank transfer');
select is(ledger.balances('19000000-0000-4000-8000-000000000001') - 'held',
  '{"paid": 0, "earned": 0, "promo": 0, "available": 0}'::jsonb,
  'the purchased Protons and the bonus leave the account before any money is paid');
select is((pg_temp.refund('test.a', 'unused', 'SUP-A-1', true) ->> 'replayed')::boolean, true,
  'the same request ID replays the recorded refund');
select is((select count(*) from ledger.operations o join ledger.operations t on o.reference = t.id::text
  where o.kind = 'claw_back' and t.principal = '19000000-0000-4000-8000-000000000001'), 2::bigint,
  'a replay claws nothing back twice');
select throws_ok($$select pg_temp.refund('test.a', 'closure', 'SUP-A-1', true)$$,
  'P0001', 'refund_request_conflict', 'one request ID cannot mean two refunds');
select is(pg_temp.refund('test.a', 'unused', 'SUP-A-2', true) ->> 'refusal', 'refund_already_recorded',
  'a second request for the same top-up is refused');
select throws_ok(format($$select ledger.reverse(%L, 'again', 'test', 'reverse-after-claw')$$,
    (select id from ledger.operations where kind = 'topup' and reference = 'matrix-payos:' || current_setting('test.a'))),
  'P0001', 'ledger_not_reversible', 'a clawed-back credit cannot also be reversed in full');

select is(atum.operator_topup_refund_transferred('SUP-A-1', 'VCB-20261007-0001', 'aws:user/refund-test')
  -> 'refund' ->> 'state', 'transferred', 'the bank transfer reference completes the refund');
select is((atum.operator_topup_refund_transferred('SUP-A-1', 'VCB-20261007-0001', 'aws:user/refund-test')
  ->> 'replayed')::boolean, true, 'recording the same transfer again changes nothing');
select throws_ok($$select atum.operator_topup_refund_transferred('SUP-A-1', 'VCB-OTHER-0002', 'aws:user/refund-test')$$,
  'P0001', 'refund_transfer_conflict', 'a transferred refund keeps its bank reference');
select throws_ok($$update atum_private.matrix_proton_topup_refunds set amount_vnd = 1 where request_id = 'SUP-A-1'$$,
  'P0001', 'refund_record_immutable', 'refund records cannot be edited');
select throws_ok($$delete from atum_private.matrix_proton_topup_refunds where request_id = 'SUP-A-1'$$,
  'P0001', 'refund_record_immutable', 'refund records cannot be deleted');

-- ── Partly spent: the used bonus is deducted ──
select pg_temp.paid_topup('19000000-0000-4000-8000-000000000002', 'test.b');
select pg_temp.spend('19000000-0000-4000-8000-000000000002', 10000000000, 'refund-test-b-spend');
select is(pg_temp.refund('test.b', 'unused', 'SUP-B-1', false) -> 'plan' -> 'refund_vnd', '85000'::jsonb,
  '90,000 unused purchased Protons less 5,000 used bonus refund 85,000 VND');
select is((pg_temp.refund('test.b', 'unused', 'SUP-B-1', false) -> 'plan' ->> 'partial')::boolean, true,
  'the plan says the refund is partial');
select is((pg_temp.refund('test.b', 'unused', 'SUP-B-1', true) -> 'balances_after' ->> 'paid')::bigint, 0::bigint,
  'the unused purchased Protons are debited, never below zero');
select ok((select bool_and(ok) from ledger.check_invariants()), 'the ledger stays balanced after refunds');

-- ── The 14-day window, account closure and nothing left ──
select pg_temp.paid_topup('19000000-0000-4000-8000-000000000003', 'test.c');
update atum_private.matrix_proton_topup_orders set paid_at = now() - interval '15 days'
  where order_code = current_setting('test.c')::bigint;
select is(pg_temp.refund('test.c', 'unused', 'SUP-C-1', false) ->> 'refusal', 'refund_window_closed',
  'an unused-Proton refund after 14 days is refused');
select is(pg_temp.refund('test.c', 'closure', 'SUP-C-1', false) -> 'plan' -> 'refund_vnd', '95000'::jsonb,
  'a section 12 closure refund has no window and no bonus deduction');
select pg_temp.spend('19000000-0000-4000-8000-000000000003', 100000000000, 'refund-test-c-spend');
select is(pg_temp.refund('test.c', 'closure', 'SUP-C-1', true) ->> 'refusal', 'refund_nothing_unspent',
  'a spent top-up is refused, with what to do instead');
select is((select count(*) from atum_private.matrix_proton_topup_refunds where request_id = 'SUP-C-1'), 0::bigint,
  'a refusal records nothing');

-- ── Failed or duplicate payments: VND only ──
-- An open order PayOS has not settled: refunding it could pay twice.
create function pg_temp.open_order(p_owner uuid, p_setting text) returns bigint language plpgsql as $$
declare v_code bigint;
begin
  insert into atum_private.matrix_proton_topup_orders
    (owner, idempotency_key, pack_id, amount_vnd, paid_micro_protons, bonus_micro_protons, checkout_origin)
  values (p_owner, gen_random_uuid(), 'protons-100k', 95000, 95000000000, 5000000000, 'https://checkout.atum.test')
  returning order_code into v_code;
  perform set_config(p_setting, v_code::text, true);
  return v_code;
end $$;
select pg_temp.open_order('19000000-0000-4000-8000-000000000004', 'test.d');
select is(pg_temp.refund('test.d', 'unused', 'SUP-D-1', false) ->> 'refusal', 'refund_order_not_paid',
  'an order that never credited cannot refund Protons');
select throws_ok($$select atum.operator_topup_refund(current_setting('test.d')::bigint, 'uncredited', 'SUP-D-2',
    'aws:user/refund-test', 95000, null, true)$$,
  'P0001', 'refund_invalid', 'an uncredited refund by order code still needs the incoming transfer reference');
select is(atum.operator_topup_refund(current_setting('test.d')::bigint, 'uncredited', 'SUP-D-2',
    'aws:user/refund-test', 95000, 'MB-IN-D2-0001', true) ->> 'refusal', 'refund_order_not_reconciled',
  'an order still open at PayOS cannot be refunded as a failed payment');
select is((select count(*) from atum_private.matrix_proton_topup_refunds where request_id = 'SUP-D-2'), 0::bigint,
  'the refused failed-payment refund records nothing');
-- PayOS settles it as expired; now the transfer that did not credit is refundable.
select atum.matrix_proton_topup_record_payment(current_setting('test.d')::bigint, 'refund-test-d', 95000, 'expired', null);
select is(atum.operator_topup_refund(current_setting('test.d')::bigint, 'uncredited', 'SUP-D-2',
    'aws:user/refund-test', 95000, ' mb-in-d2-0001 ', true) -> 'refund' -> 'amount_vnd', '95000'::jsonb,
  'a settled order whose transfer did not credit is refunded in full');
select is((select incoming_reference from atum_private.matrix_proton_topup_refunds where request_id = 'SUP-D-2'),
  'MBIND20001', 'the incoming reference is stored normalised: upper case, no spaces or separators');
-- B1: the same transfer, asked for again with no order code, is the same transfer.
select is(atum.operator_topup_refund(null, 'uncredited', 'SUP-D-7', 'aws:user/refund-test', 95000,
    'MB-IN-D2-0001', true) ->> 'refusal', 'refund_already_recorded',
  'a transfer refunded by order code cannot be refunded again by its reference without one');
select is((select count(*) from atum_private.matrix_proton_topup_refunds where request_id = 'SUP-D-7'), 0::bigint,
  'the second ticket records nothing');
-- The person's view: refunded, not credited, never shown as paid.
select is(atum.matrix_proton_topup_order('19000000-0000-4000-8000-000000000004',
    (select id from atum_private.matrix_proton_topup_orders where order_code = current_setting('test.d')::bigint))
    - array['id', 'package_id', 'amount_vnd', 'paid_protons', 'bonus_protons', 'total_protons', 'order_code',
            'checkout_url', 'created_at', 'payment']
    - 'refund',
  '{"status": "expired", "paid_at": null, "credited": false}'::jsonb,
  'an order refunded as a failed payment shows as expired and not credited');
select is((ledger.balances('19000000-0000-4000-8000-000000000004') ->> 'available')::bigint, 0::bigint,
  'an uncredited refund moves no Protons');
-- A delayed PayOS confirmation of the refunded payment: recorded, never credited.
select is((atum.matrix_proton_topup_record_payment(current_setting('test.d')::bigint, 'refund-test-d', 95000, 'paid', null)
    ->> 'refunded')::boolean, true,
  'a late paid for a payment refunded as failed returns the refunded marker instead of an error');
select is((ledger.balances('19000000-0000-4000-8000-000000000004') ->> 'available')::bigint, 0::bigint,
  'the late paid credits no Protons: never both the VND and the Protons');
select is((select status from atum_private.matrix_proton_topup_orders where order_code = current_setting('test.d')::bigint),
  'paid', 'the late paid status is still recorded');
select is(atum.matrix_proton_topup_order('19000000-0000-4000-8000-000000000004',
    (select id from atum_private.matrix_proton_topup_orders where order_code = current_setting('test.d')::bigint))
    - array['id', 'package_id', 'amount_vnd', 'paid_protons', 'bonus_protons', 'total_protons', 'order_code',
                      'checkout_url', 'created_at', 'payment', 'refund'],
  '{"status": "expired", "paid_at": null, "credited": false}'::jsonb,
  'after a late PayOS paid the person still sees the refunded order as expired, not credited');
select is((atum.matrix_proton_topup_order('19000000-0000-4000-8000-000000000004',
    (select id from atum_private.matrix_proton_topup_orders where order_code = current_setting('test.d')::bigint))
    -> 'refund') - 'created_at' - 'transferred_at',
  '{"category": "uncredited", "state": "awaiting_transfer", "amount_vnd": 95000}'::jsonb,
  'the person''s view carries the refund of the order''s payment');
select is(atum.matrix_proton_topup_record_payment(current_setting('test.d')::bigint, 'refund-test-d', 95000, 'paid', null)
    ->> 'status', 'expired', 'the payment recorder''s answer never presents the refunded order as paid');
select is((atum.matrix_proton_topup_record_payment(current_setting('test.d')::bigint, 'refund-test-d', 95000, 'paid', null)
    ->> 'refunded')::boolean, true, 'a repeated paid notification replays the marker and credits nothing');
select is((select count(*) from ledger.operations where principal = '19000000-0000-4000-8000-000000000004'), 0::bigint,
  'no ledger operation exists for the refunded order');
select is(pg_temp.refund('test.d', 'unused', 'SUP-D-5', false) ->> 'refusal', 'refund_already_recorded',
  'an order refunded as failed cannot also be refunded as unused Protons');
select is(jsonb_array_length(atum.operator_refunds_due(0) -> 'paid_after_failed_refund'), 1,
  'support sees the order PayOS confirmed after its failed-payment refund');

-- Defence in depth: an uncredited refund recorded while the order was pending (as an
-- older tool could) still stops a later paid from crediting.
select pg_temp.open_order('19000000-0000-4000-8000-000000000006', 'test.f');
insert into atum_private.matrix_proton_topup_refunds
  (request_id, order_id, owner, order_status, category, actor, incoming_reference, amount_vnd)
select 'SUP-F-1', id, owner, status, 'uncredited', 'aws:user/refund-test', 'MBINF10001', 95000
  from atum_private.matrix_proton_topup_orders where order_code = current_setting('test.f')::bigint;
select throws_ok($$insert into atum_private.matrix_proton_topup_refunds
    (request_id, order_id, owner, order_status, category, actor, amount_vnd)
  select 'SUP-F-2', id, owner, status, 'uncredited', 'aws:user/refund-test', 95000
    from atum_private.matrix_proton_topup_orders where order_code = current_setting('test.f')::bigint$$,
  '23514', null, 'the table itself refuses an uncredited refund without its incoming transfer reference');
select throws_ok($$insert into atum_private.matrix_proton_topup_refunds
    (request_id, category, actor, incoming_reference, amount_vnd)
  values ('SUP-F-3', 'uncredited', 'aws:user/refund-test', 'mb-in-f3-0001', 95000)$$,
  '23514', null, 'the table refuses an incoming reference that is not normalised');
select throws_ok($$insert into atum_private.matrix_proton_topup_refunds
    (request_id, category, actor, incoming_reference, amount_vnd)
  values ('SUP-F-4', 'uncredited', 'aws:user/refund-test', 'MB-IN-F4-0001', 95000)$$,
  '23514', null, 'the table refuses an incoming reference that still carries separators');
select is((atum.matrix_proton_topup_record_payment(current_setting('test.f')::bigint, 'refund-test-f', 95000, 'paid', null)
    ->> 'refunded')::boolean, true, 'paid after an uncredited refund on a pending order is marked refunded');
select is((ledger.balances('19000000-0000-4000-8000-000000000006') ->> 'available')::bigint, 0::bigint,
  'an uncredited refund on a pending order, then paid, credits 0');

-- A duplicate transfer for a paid order needs that transfer's own bank reference.
select throws_ok($$select atum.operator_topup_refund(current_setting('test.b')::bigint, 'uncredited', 'SUP-B-2',
    'aws:user/refund-test', 95000, null, true)$$,
  'P0001', 'refund_invalid', 'an uncredited refund of a paid order without the duplicate transfer reference is refused');
select is(atum.operator_topup_refund(current_setting('test.b')::bigint, 'uncredited', 'SUP-B-3',
    'aws:user/refund-test', 95000, 'MB-DUP-445566', true) -> 'refund' ->> 'order_status_at_refund', 'paid',
  'a duplicate transfer for a paid order is refunded by its own reference');
select is(atum.operator_topup_refund(null, 'uncredited', 'SUP-B-4', 'aws:user/refund-test', 95000,
    'mb-dup-445566', true) ->> 'refusal', 'refund_already_recorded',
  'the same incoming transfer, in another case, cannot be refunded again under another request');
select throws_ok($$select atum.operator_topup_refund(current_setting('test.b')::bigint, 'unused', 'SUP-B-5',
    'aws:user/refund-test', null, 'MB-DUP-445566', false)$$,
  'P0001', 'refund_invalid', 'an incoming reference belongs only to an uncredited refund');

-- ── One outgoing bank transfer pays one refund ──
select throws_ok($$select atum.operator_topup_refund_transferred('SUP-B-3', 'VCB-20261007-0001', 'aws:user/refund-test')$$,
  'P0001', 'refund_bank_reference_used', 'an outgoing reference already recorded for another refund is refused');
select throws_ok($$select atum.operator_topup_refund_transferred('SUP-B-3', ' vcb-20261007-0001 ', 'aws:user/refund-test')$$,
  'P0001', 'refund_bank_reference_used', 'the same outgoing reference in another case or with spaces is refused too');
select throws_ok($$update atum_private.matrix_proton_topup_refunds
     set state = 'transferred', bank_reference = 'VCB-20261007-0001', transfer_actor = 'aws:user/refund-test',
         transferred_at = clock_timestamp()
   where request_id = 'SUP-B-3'$$,
  '23505', null, 'the table itself keeps one outgoing reference to one refund');
select is((select state from atum_private.matrix_proton_topup_refunds where request_id = 'SUP-B-3'), 'awaiting_transfer',
  'the refused transfer records nothing');
select is(atum.operator_topup_refund_transferred('SUP-B-3', 'VCB-20261007-0002', 'aws:user/refund-test')
  -> 'refund' ->> 'state', 'transferred', 'the refund''s own outgoing transfer is recorded');

select throws_ok($$select atum.operator_topup_refund(null, 'uncredited', 'SUP-D-3', 'aws:user/refund-test', 95000, null, true)$$,
  'P0001', 'refund_invalid', 'a transfer matching no order needs its incoming bank reference');
select is((atum.operator_topup_refund(null, 'uncredited', 'SUP-D-4', 'aws:user/refund-test', 50000,
    'MB-IN-778899', true) ->> 'applied')::boolean, true,
  'a transfer matching no order is recorded by its incoming reference');
select is(atum.operator_topup_refund(null, 'uncredited', 'SUP-D-6', 'aws:user/refund-test', 50000,
    'MB-IN-778899', true) ->> 'refusal', 'refund_already_recorded',
  'a second ticket for the same unmatched transfer is refused');
select is((select count(*) from atum_private.matrix_proton_topup_refunds where incoming_reference = 'MBIN778899'),
  1::bigint, 'one incoming transfer has one refund row');

-- ── Separators do not make a second transfer ──
select is((atum.operator_topup_refund(null, 'uncredited', 'SUP-K-1', 'aws:user/refund-test', 95000,
    'FT123', true) ->> 'applied')::boolean, true, 'an unmatched transfer FT123 is refunded');
select is(atum.operator_topup_refund(null, 'uncredited', 'SUP-K-2', 'aws:user/refund-test', 95000,
    'ft-123', true) ->> 'refusal', 'refund_already_recorded',
  'FT123 and ft-123 are one incoming transfer: refunded once');
select is(atum.operator_topup_refund(null, 'uncredited', 'SUP-K-3', 'aws:user/refund-test', 95000,
    'F.T/1:2#3_', false) ->> 'refusal', 'refund_already_recorded',
  'every separator - . _ : / # is ignored when comparing references');
select throws_ok($$insert into atum_private.matrix_proton_topup_refunds
    (request_id, category, actor, incoming_reference, amount_vnd)
  values ('SUP-K-4', 'uncredited', 'aws:user/refund-test', 'FT123', 95000)$$,
  '23505', null, 'the table itself keeps one row per incoming transfer');
select throws_ok($$select atum.operator_topup_refund(null, 'uncredited', 'SUP-K-5', 'aws:user/refund-test', 95000,
    'A-.-B', false)$$,
  'P0001', 'refund_invalid', 'a reference with fewer than 3 letters or digits once normalised is refused');
select is((select count(*) from atum_private.matrix_proton_topup_refunds where request_id like 'SUP-K-%'), 1::bigint,
  'the refused tickets record nothing');

-- ── An order-linked transfer must match the order's amount (M1) ──
select pg_temp.open_order('19000000-0000-4000-8000-000000000008', 'test.h');
select atum.matrix_proton_topup_record_payment(current_setting('test.h')::bigint, 'refund-test-h', 95000, 'cancelled', null);
select is(atum.operator_topup_refund(current_setting('test.h')::bigint, 'uncredited', 'SUP-H-1',
    'aws:user/refund-test', 950000, 'MB-IN-H1-0001', true) ->> 'refusal', 'refund_amount_mismatch',
  'a received amount that differs from the order (a typo) is refused, not paid out');
select is((select count(*) from atum_private.matrix_proton_topup_refunds where request_id = 'SUP-H-1'), 0::bigint,
  'the refused amount records nothing');
select throws_ok($$select atum.operator_topup_refund(current_setting('test.h')::bigint, 'uncredited', 'SUP-H-1',
    'aws:user/refund-test', 950000, 'MB-IN-H1-0001', true, 95000)$$,
  'P0001', 'refund_invalid', 'the wrong-amount override must repeat the received amount');
select throws_ok($$select atum.operator_topup_refund(current_setting('test.h')::bigint, 'uncredited', 'SUP-H-1',
    'aws:user/refund-test', 95000, 'MB-IN-H1-0001', true, 95000)$$,
  'P0001', 'refund_invalid', 'the override is refused when the amounts already match');
select throws_ok($$select atum.operator_topup_refund(null, 'uncredited', 'SUP-H-2',
    'aws:user/refund-test', 50000, 'MB-IN-H2-0001', true, 50000)$$,
  'P0001', 'refund_invalid', 'the override needs an order to differ from');
select is(atum.operator_topup_refund(current_setting('test.h')::bigint, 'uncredited', 'SUP-H-1',
    'aws:user/refund-test', 90000, 'MB-IN-H1-0001', true, 90000) -> 'refund' -> 'wrong_amount', 'true'::jsonb,
  'a different amount named explicitly is refunded as received and recorded as overridden');
select throws_ok($$select atum.operator_topup_refund(current_setting('test.h')::bigint, 'uncredited', 'SUP-H-1',
    'aws:user/refund-test', 90000, 'MB-IN-H1-0001', true)$$,
  'P0001', 'refund_request_conflict', 'a replay must repeat the override');

-- ── The person's view of credited and refunded top-ups (M3) ──
select is((atum.matrix_proton_topup_order('19000000-0000-4000-8000-000000000001',
    (select id from atum_private.matrix_proton_topup_orders where order_code = current_setting('test.a')::bigint))
    - array['id', 'package_id', 'amount_vnd', 'paid_protons', 'bonus_protons', 'total_protons', 'order_code',
            'checkout_url', 'created_at', 'payment', 'paid_at'])
    #- '{refund,created_at}' #- '{refund,transferred_at}',
  '{"status": "paid", "credited": true, "refund": {"category": "unused", "state": "transferred", "amount_vnd": 95000}}'::jsonb,
  'a credited top-up refunded later stays paid and carries its refund');
select is(atum.matrix_proton_topup_order('19000000-0000-4000-8000-000000000003',
    (select id from atum_private.matrix_proton_topup_orders where order_code = current_setting('test.c')::bigint))
    -> 'refund', 'null'::jsonb, 'a top-up without a refund carries none');
select is(atum.matrix_proton_topup_order('19000000-0000-4000-8000-000000000002',
    (select id from atum_private.matrix_proton_topup_orders where order_code = current_setting('test.b')::bigint))
    #>> '{refund,category}', 'unused',
  'a duplicate-transfer refund of a paid order is not presented as the order''s refund');

-- ── An open hold: wait instead of losing the held Protons ──
select pg_temp.paid_topup('19000000-0000-4000-8000-000000000007', 'test.g');
select set_config('test.g_hold', ledger.hold('19000000-0000-4000-8000-000000000007', 1000000000, 'usage', 'refund-test-g')
  ->> 'hold', true);
select is(pg_temp.refund('test.g', 'unused', 'SUP-G-1', true) ->> 'refusal', 'refund_hold_open',
  'a top-up refund waits while Protons are held');
select ledger.release(current_setting('test.g_hold')::uuid, 'refund-test-g:release');
select is(pg_temp.refund('test.g', 'unused', 'SUP-G-1', true) -> 'refund' -> 'amount_vnd', '95000'::jsonb,
  'after the hold is released the whole top-up is refundable');

-- ── Overdue transfers ──
select ok(jsonb_array_length(atum.operator_refunds_due(0) -> 'awaiting_transfer') >= 1,
  'refunds awaiting their bank transfer are listed for follow-up');
select is(jsonb_array_length(atum.operator_refunds_due(null) -> 'awaiting_transfer'), 0,
  'nothing recorded today is overdue after 7 days');

-- ── ledger.claw_back directly ──
select set_config('test.e_topup', ledger.topup('19000000-0000-4000-8000-000000000005', 10000000, 'refund-test-e',
  'refund-test-e') ->> 'operation', true);
select throws_ok(format($$select ledger.claw_back(%L, 10000001, 'x', 'test', 'claw-too-much')$$, current_setting('test.e_topup')),
  'P0001', 'ledger_invalid_argument', 'a claw-back never exceeds the original credit');
select lives_ok(format($$select ledger.reverse(%L, 'x', 'test', 'reverse-e')$$, current_setting('test.e_topup')),
  'an untouched credit can still be reversed');
select throws_ok(format($$select ledger.claw_back(%L, 1, 'x', 'test', 'claw-after-reverse')$$, current_setting('test.e_topup')),
  'P0001', 'ledger_not_reversible', 'a reversed credit cannot be clawed back');

-- ── Support lookup ──
insert into atum_private.aliases (handle, state, principal, generation, policy_version)
values ('refundtester', 'assigned', '19000000-0000-4000-8000-000000000002', 1,
  (select max(version) from atum_private.alias_policy_versions));
select is(atum.operator_support_lookup(current_setting('test.a')) -> 'principal' ->> 'id',
  '19000000-0000-4000-8000-000000000001', 'support finds a person by order code');
select is(atum.operator_support_lookup('@refundtester') -> 'principal' ->> 'id',
  '19000000-0000-4000-8000-000000000002', 'support finds a person by @handle');
select is((atum.operator_support_lookup('@nobody_here') ->> 'found')::boolean, false, 'an unknown handle is not found');
select ok(atum.operator_support_lookup('19000000-0000-4000-8000-000000000001')::text
    !~ '(qr_code|checkout_url|account_number|account_name|provider_id|email)',
  'the lookup carries no payment instructions, checkout link or e-mail');

-- ── Privileges ──
select ok(has_function_privilege('ledger_operator', 'atum.operator_topup_refund(bigint,text,text,text,bigint,text,boolean,bigint)', 'execute')
  and has_function_privilege('ledger_operator', 'atum.operator_support_lookup(text)', 'execute')
  and has_function_privilege('ledger_operator', 'atum.operator_refunds_due(integer)', 'execute')
  and has_function_privilege('ledger_operator', 'ledger.reverse(uuid,text,text,text)', 'execute'),
  'the operator role can refund, look up and reverse');
select ok(not has_function_privilege('ledger_operator', 'ledger.claw_back(uuid,bigint,text,text,text)', 'execute')
  and not has_function_privilege('ledger_operator', 'ledger.topup(uuid,bigint,text,text)', 'execute')
  and not has_function_privilege('ledger_operator', 'ledger.hold(uuid,bigint,text,text)', 'execute')
  and not has_table_privilege('ledger_operator', 'atum_private.matrix_proton_topup_refunds', 'select'),
  'the operator role cannot mint, spend, claw back directly or read tables');
select ok(not has_function_privilege('service_role', 'atum.operator_topup_refund(bigint,text,text,text,bigint,text,boolean,bigint)', 'execute')
  and not has_function_privilege('service_role', 'atum.operator_support_lookup(text)', 'execute')
  and not has_function_privilege('authenticated', 'atum.operator_support_lookup(text)', 'execute')
  and not has_function_privilege('service_role', 'atum.operator_refunds_due(integer)', 'execute'),
  'the shell and signed-in users cannot refund or look people up');
select ok(has_function_privilege('service_role', 'atum.matrix_proton_topup_record_payment(bigint,text,bigint,text,text)', 'execute')
  and not has_function_privilege('authenticated', 'atum.matrix_proton_topup_record_payment(bigint,text,bigint,text,text)', 'execute'),
  'the redefined payment recorder keeps its service-only grant');
select ok(not has_function_privilege('service_role', 'ledger.claw_back(uuid,bigint,text,text,text)', 'execute')
  and not has_function_privilege('ledger_service', 'ledger.claw_back(uuid,bigint,text,text,text)', 'execute'),
  'no service can claw back');

-- The test runner is not a superuser: it administers ledger_operator (it created the
-- role) but is not a member. Join it for this rolled-back transaction only.
grant ledger_operator to current_user;
set local role ledger_operator;
select set_config('test.as_operator', atum.operator_support_lookup(current_setting('test.b')) -> 'principal' ->> 'id', true);
reset role;
select is(current_setting('test.as_operator'), '19000000-0000-4000-8000-000000000002',
  'the lookup runs under the operator role alone');

select * from finish();
rollback;
