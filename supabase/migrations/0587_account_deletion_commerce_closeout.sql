-- Account deletion D4: refund-first commerce closeout for S6.
--
-- 0573 completes S6 only for an empty account (`commerce_empty_verified`) and
-- 0561 reports `refundEligible` as a paid-balance hint. This migration adds:
--   1. a per-source refund decision (Apple Production credits allocated against
--      the remaining paid balance, newest first; any other paid remainder; promo
--      Protons are never refundable),
--   2. a refund-first operator closeout: decide -> resolve every refund line
--      with retained evidence -> close the wallet and legacy commerce,
--   3. an S6 `commerce_closeout_verified` transition that requires the closed
--      receipt and a still-clean wallet.
--      Once a request has a decision (and the switch is on), the receipt is
--      the only way through S6.
-- The closeout is default-off (account_deletion_commerce_settings). With the
-- switch off, S6 behaves exactly as 0573. No purchase path is added or
-- changed; Production Apple checkout stays closed by 0570's CHECK.
-- Reuses: ledger._balances/_lock/_move/_record/_tr/_system (0143, 0571),
-- apple_transactions refund columns (0570, 0571), the 0571/0576 refund
-- adjustments, account_deletion_validate and account_deletion_blockers.
begin;
set local lock_timeout='5s';
set local statement_timeout='60s';

do $$ begin
  if to_regprocedure('atum_private.account_deletion_operator_step(uuid,text,text,text,text)') is null
    or to_regprocedure('atum_private.account_deletion_validate(uuid,text)') is null
    or to_regclass('atum_private.apple_refund_adjustments') is null
    or to_regprocedure('atum.apple_refund_transaction(text,text,uuid)') is null then
    raise exception '0587 requires D2 (0573) and the 0570/0571 Apple forward port';
  end if;
end $$;

-- Add the closure sink and widen the installed kinds, including 0190's
-- claw_back on the held lineage. NOT VALID skips a scan of existing operations,
-- all of which satisfy the narrower predecessor.
do $ledger$
declare def text; widened text; extra text;
begin
  select pg_get_constraintdef(oid) into strict def from pg_constraint
    where conrelid='ledger.system_accounts'::regclass and conname='system_accounts_name_check';
  if position('''account_closure''' in def)=0 then
    widened:=regexp_replace(def,'\]\)\)\)$',', ''account_closure''::text])))');
    if widened=def then raise exception '0587 system account check drift: %',def; end if;
    alter table ledger.system_accounts drop constraint system_accounts_name_check;
    execute 'alter table ledger.system_accounts add constraint system_accounts_name_check '||widened;
  end if;
  select pg_get_constraintdef(oid) into strict def from pg_constraint
    where conrelid='ledger.operations'::regclass and conname='operations_kind_check';
  extra:=concat_ws('',
    case when position('''account_closure''' in def)=0 then ', ''account_closure''::text' end,
    case when position('''claw_back''' in def)=0 then ', ''claw_back''::text' end);
  if extra<>'' then
    widened:=regexp_replace(def,'\]\)\)\)$',extra||'])))');
    if widened=def then raise exception '0587 operation kind check drift: %',def; end if;
    alter table ledger.operations drop constraint operations_kind_check;
    execute 'alter table ledger.operations add constraint operations_kind_check '||widened||' not valid';
  end if;
end $ledger$;
-- Revenue-like: it only ever receives expired Protons.
insert into ledger.system_accounts(name,account)
select 'account_closure',(ledger.pgledger_create_account('system:account_closure','PROTON_MICRO',false,true)).id
where not exists(select 1 from ledger.system_accounts where name='account_closure');

-- Adopt the installed 0190 refund authority. The held release lineage needs
-- the same record, idempotency and transfer RPCs, without replaying old
-- ledger.reverse, checkout projections or the PayOS payment recorder.
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'ledger_operator') then
    -- NOLOGIN like ledger_service: an operator enables login with a password per
    -- environment only when refunds or support lookups are needed.
    create role ledger_operator nologin;
  end if;
end $$;

do $held_refunds$
declare reverse_body text; reverse_marker text:='where kind = ''reverse'' and reference = p_operation::text';
begin
  if to_regclass('atum_private.matrix_proton_topup_refunds') is null then
    -- The 0393 public wrapper delegates top-ups to the held 0143 predecessor.
    -- Preserve 0190's mutual exclusion under its existing reversal lock.
    reverse_body:=pg_get_functiondef('ledger._reverse_pre_0393(uuid,text,text,text)'::regprocedure);
    if length(reverse_body)-length(replace(reverse_body,reverse_marker,''))<>length(reverse_marker) then
      raise exception '0587 held ledger reversal predecessor drift';
    end if;
    execute replace(reverse_body,reverse_marker,
      'where kind in (''reverse'',''claw_back'') and reference = p_operation::text');

create unique index operations_clawed_back_once on ledger.operations (reference) where kind = 'claw_back';

create function ledger.claw_back(p_operation uuid, p_amount bigint, p_reason text, p_actor text, p_key text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  fp text := ledger._fingerprint(jsonb_build_array('claw_back', p_operation, p_amount, p_reason, p_actor));
  op uuid := gen_random_uuid();
  o ledger.operations;
  credited text;
  source text;
  original bigint;
  transfers integer;
  r jsonb;
begin
  if p_operation is null or p_amount is null or p_amount <= 0 or p_reason is null
    or length(p_reason) not between 1 and 500 or p_actor is null or length(p_actor) not between 1 and 200 then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  r := ledger._replay('claw_back', p_key, fp);
  if r is not null then return r; end if;
  -- The reversal lock: a claw-back and a reversal of one operation serialize.
  perform pg_advisory_xact_lock(hashtextextended('ledger.reverse:' || p_operation::text, 0));
  select * into o from ledger.operations where id = p_operation;
  if not found or o.kind not in ('topup', 'grant_promo')
    or exists (select 1 from ledger.operations where kind in ('reverse', 'claw_back')
               and reference = p_operation::text) then
    perform ledger._fail('ledger_not_reversible');
  end if;
  select count(*), min(t.to_account_id), min(t.from_account_id), min(t.amount)::bigint
    into transfers, credited, source, original
  from ledger.pgledger_transfers t where t.metadata ->> 'operation' = p_operation::text;
  if transfers <> 1 then perform ledger._fail('ledger_not_reversible'); end if;
  if p_amount > original then perform ledger._fail('ledger_invalid_argument'); end if;
  perform ledger._lock(array[credited, source]);
  perform ledger._move(op, 'claw_back', p_operation::text, array[ledger._tr(credited, source, p_amount)]);
  r := jsonb_build_object('operation', op, 'kind', 'claw_back', 'clawed_back_operation', p_operation,
    'clawed_back_kind', o.kind, 'principal', o.principal, 'amount', p_amount, 'original', original,
    'reason', p_reason, 'actor', p_actor, 'balances', ledger._balances(o.principal));
  return ledger._record(op, 'claw_back', p_key, fp, o.principal, p_operation::text, r);
end $$;

-- ── Top-up refund records ───────────────────────────────────────────────────────────
-- Append-only: one row per operator request, and the only later change is the
-- single awaiting_transfer -> transferred step that records the bank reference.
create table atum_private.matrix_proton_topup_refunds (
  id uuid primary key default gen_random_uuid(),
  request_id text not null unique check (request_id ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{2,63}$'),
  order_id uuid references atum_private.matrix_proton_topup_orders (id) on delete restrict,
  owner uuid references atum.principals (id) on delete restrict,
  category text not null check (category in ('unused', 'closure', 'uncredited')),
  -- The order's status when the refund was recorded: an uncredited refund of an order
  -- that was not paid refunded that order's own payment (record_payment then never
  -- credits it); one of a paid order refunded a duplicate transfer.
  order_status text check (order_status is null or order_status in ('creating', 'pending', 'paid', 'cancelled', 'expired')),
  actor text not null check (actor ~ '^[A-Za-z0-9._@:+/-]{1,128}$'),
  -- Stored normalised: upper case, without spaces or the separators - . _ : / # (banks
  -- print one reference as FT123, ft-123 or FT.123). The same expression normalises the
  -- function's input and builds the unique index below.
  incoming_reference text check (incoming_reference is null or (incoming_reference ~ '^[A-Z0-9]{3,100}$'
    and incoming_reference = upper(regexp_replace(btrim(incoming_reference), '[-._:/#]', '', 'g')))),
  -- An order-linked uncredited refund whose received amount differs from the order's,
  -- recorded only when the operator named that amount explicitly (--wrong-amount-vnd).
  wrong_amount boolean not null default false,
  refunded_paid_micro_protons bigint not null default 0 check (refunded_paid_micro_protons >= 0),
  clawed_promo_micro_protons bigint not null default 0 check (clawed_promo_micro_protons >= 0),
  used_bonus_micro_protons bigint not null default 0 check (used_bonus_micro_protons >= 0),
  amount_vnd bigint not null check (amount_vnd > 0 and amount_vnd <= 1000000000),
  paid_claw_back uuid references ledger.operations (id),
  promo_claw_back uuid references ledger.operations (id),
  state text not null default 'awaiting_transfer' check (state in ('awaiting_transfer', 'transferred')),
  bank_reference text check (bank_reference is null or (bank_reference ~ '^[A-Za-z0-9][A-Za-z0-9._:/#-]{2,99}$'
    and bank_reference = upper(btrim(bank_reference)))),
  transfer_actor text check (transfer_actor is null or transfer_actor ~ '^[A-Za-z0-9._@:+/-]{1,128}$'),
  created_at timestamptz not null default clock_timestamp(),
  transferred_at timestamptz,
  check ((state = 'transferred') = (bank_reference is not null)),
  check ((bank_reference is null) = (transfer_actor is null) and (bank_reference is null) = (transferred_at is null)),
  check (category = 'uncredited' or (order_id is not null and owner is not null
    and refunded_paid_micro_protons > 0 and paid_claw_back is not null)),
  check (category <> 'uncredited' or (refunded_paid_micro_protons = 0 and clawed_promo_micro_protons = 0
    and used_bonus_micro_protons = 0 and paid_claw_back is null and promo_claw_back is null
    and incoming_reference is not null)),
  check (category = 'uncredited' or incoming_reference is null),
  check (not wrong_amount or (category = 'uncredited' and order_id is not null)),
  check ((clawed_promo_micro_protons > 0) = (promo_claw_back is not null)),
  check ((order_id is null) = (order_status is null)),
  check (category = 'uncredited' or order_status = 'paid')
);
-- One Proton refund per top-up; one recorded failed/duplicate transfer per order.
create unique index matrix_proton_topup_refunds_once on atum_private.matrix_proton_topup_refunds (order_id)
  where category <> 'uncredited';
create unique index matrix_proton_topup_refunds_uncredited_once on atum_private.matrix_proton_topup_refunds (order_id)
  where category = 'uncredited' and order_id is not null;
-- One incoming bank transfer is refunded once, whatever request or ticket asks again,
-- with or without an order code. Built on the normalised value, so a reference typed
-- in another case, with spaces or with separators is still the same transfer.
create unique index matrix_proton_topup_refunds_incoming_once on atum_private.matrix_proton_topup_refunds
  (upper(regexp_replace(btrim(incoming_reference), '[-._:/#]', '', 'g'))) where incoming_reference is not null;
-- One outgoing bank transfer pays one refund: a reference recorded against a second
-- refund would show that person as paid when they were not.
create unique index matrix_proton_topup_refunds_bank_reference_once on atum_private.matrix_proton_topup_refunds
  (bank_reference) where bank_reference is not null;
create index matrix_proton_topup_refunds_awaiting on atum_private.matrix_proton_topup_refunds (created_at)
  where state = 'awaiting_transfer';
create index matrix_proton_topup_refunds_owner on atum_private.matrix_proton_topup_refunds (owner, created_at desc);
alter table atum_private.matrix_proton_topup_refunds enable row level security;
revoke all on table atum_private.matrix_proton_topup_refunds from public, anon, authenticated, service_role;

create function atum_private.matrix_proton_topup_refund_guard() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'refund_record_immutable' using errcode = 'P0001';
  end if;
  if old.state <> 'awaiting_transfer' or new.state <> 'transferred'
    or (to_jsonb(new) - array['state', 'bank_reference', 'transfer_actor', 'transferred_at'])
       is distinct from (to_jsonb(old) - array['state', 'bank_reference', 'transfer_actor', 'transferred_at']) then
    raise exception 'refund_record_immutable' using errcode = 'P0001';
  end if;
  return new;
end $$;
create trigger matrix_proton_topup_refund_guard before update or delete on atum_private.matrix_proton_topup_refunds
  for each row execute function atum_private.matrix_proton_topup_refund_guard();

create function atum_private.matrix_proton_topup_refund_json(v atum_private.matrix_proton_topup_refunds)
returns jsonb language sql stable set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object(
    'request_id', v.request_id, 'category', v.category, 'state', v.state,
    'order_code', (select o.order_code from atum_private.matrix_proton_topup_orders o where o.id = v.order_id),
    'order_status_at_refund', v.order_status,
    'owner', v.owner, 'actor', v.actor, 'incoming_reference', v.incoming_reference, 'wrong_amount', v.wrong_amount,
    'refunded_paid_micro_protons', v.refunded_paid_micro_protons,
    'clawed_promo_micro_protons', v.clawed_promo_micro_protons,
    'used_bonus_micro_protons', v.used_bonus_micro_protons,
    'amount_vnd', v.amount_vnd, 'paid_claw_back', v.paid_claw_back, 'promo_claw_back', v.promo_claw_back,
    'bank_reference', v.bank_reference, 'transfer_actor', v.transfer_actor,
    'created_at', v.created_at, 'transferred_at', v.transferred_at)
$$;

-- The refund plan for one top-up, or a refusal with what the operator can do
-- instead. With p_apply it claws the Protons back and records the refund in the
-- same transaction; without it nothing is written. Idempotent by p_request_id:
-- the same request returns its recorded refund, a different one is refused.
-- p_wrong_amount_vnd is the explicit override for an order-linked uncredited refund
-- whose received amount differs from the order's: it must repeat p_received_vnd.
create function atum.operator_topup_refund(
  p_order_code bigint, p_category text, p_request_id text, p_actor text,
  p_received_vnd bigint, p_incoming_reference text, p_apply boolean, p_wrong_amount_vnd bigint default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  -- The incoming bank reference, normalised exactly as the table check and the unique
  -- index: upper case, without spaces or the separators - . _ : / #.
  v_ref text := upper(regexp_replace(btrim(p_incoming_reference), '[-._:/#]', '', 'g'));
  v_order atum_private.matrix_proton_topup_orders;
  v_refund atum_private.matrix_proton_topup_refunds;
  v_topup ledger.operations;
  v_promo ledger.operations;
  v_balances jsonb;
  v_unused bigint;
  v_promo_claw bigint := 0;
  v_used_bonus bigint := 0;
  v_vnd bigint;
  v_reason text;
  v_paid_op jsonb;
  v_promo_op jsonb;
  v_plan jsonb;
  micro constant bigint := 1000000;
begin
  if p_category is null or p_category not in ('unused', 'closure', 'uncredited')
    or p_request_id is null or p_request_id !~ '^[A-Za-z0-9][A-Za-z0-9._:-]{2,63}$'
    or p_actor is null or p_actor !~ '^[A-Za-z0-9._@:+/-]{1,128}$' or p_apply is null
    or (p_incoming_reference is not null and (btrim(p_incoming_reference) !~ '^[A-Za-z0-9][A-Za-z0-9._:/#-]{2,99}$'
        or v_ref !~ '^[A-Z0-9]{3,100}$'))
    -- Every uncredited refund names the incoming transfer it returns: the operator has
    -- seen it in the bank, and one transfer is then refunded once, by code or without.
    or (p_category = 'uncredited' and (p_received_vnd is null or p_received_vnd not between 1 and 1000000000
        or v_ref is null))
    or (p_category <> 'uncredited' and (p_order_code is null or p_received_vnd is not null
        or v_ref is not null))
    or (p_wrong_amount_vnd is not null and (p_category <> 'uncredited' or p_order_code is null
        or p_wrong_amount_vnd <> p_received_vnd)) then
    raise exception 'refund_invalid' using errcode = 'P0001';
  end if;
  perform atum_private.account_deletion_commerce_enabled();
  v_reason := 'refund:' || p_category || ':' || p_request_id;

  if p_order_code is not null then
    select * into v_order from atum_private.matrix_proton_topup_orders where order_code = p_order_code;
    if not found then
      return jsonb_build_object('ok', false, 'refusal', 'refund_order_not_found',
        'hint', 'No Matrix top-up has this order code. Check the code on the transfer receipt; a transfer that matches no order is category uncredited without an order code.');
    end if;
    -- The top-up lock: no new order or refund for this owner interleaves.
    perform pg_advisory_xact_lock(hashtextextended('matrix-proton-topup:' || v_order.owner::text, 161));
    select * into v_order from atum_private.matrix_proton_topup_orders where id = v_order.id for update;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('matrix-proton-topup-refund:' || p_request_id, 161));

  select * into v_refund from atum_private.matrix_proton_topup_refunds where request_id = p_request_id;
  if found then
    -- The actor may differ on a retry (another operator); the request decides.
    if v_refund.category <> p_category or v_refund.order_id is distinct from v_order.id
      or (p_category = 'uncredited' and v_refund.amount_vnd <> p_received_vnd)
      or v_refund.incoming_reference is distinct from v_ref
      or v_refund.wrong_amount <> (p_wrong_amount_vnd is not null) then
      raise exception 'refund_request_conflict' using errcode = 'P0001';
    end if;
    return jsonb_build_object('ok', true, 'applied', true, 'replayed', true,
      'refund', atum_private.matrix_proton_topup_refund_json(v_refund));
  end if;

  if p_category = 'uncredited' then
    if v_order.id is not null and exists (select 1 from atum_private.matrix_proton_topup_refunds
        where order_id = v_order.id and category = 'uncredited') then
      return jsonb_build_object('ok', false, 'refusal', 'refund_already_recorded',
        'existing', (select atum_private.matrix_proton_topup_refund_json(r) from atum_private.matrix_proton_topup_refunds r
                     where r.order_id = v_order.id and r.category = 'uncredited'),
        'hint', 'This order already has a recorded failed/duplicate transfer refund. A second duplicate transfer needs its own incoming reference and no order code.');
    end if;
    -- One incoming bank transfer is refunded once, whichever ticket asks and whether
    -- or not it names an order.
    perform pg_advisory_xact_lock(hashtextextended('matrix-proton-topup-refund-incoming:' || v_ref, 161));
    select * into v_refund from atum_private.matrix_proton_topup_refunds
      where upper(regexp_replace(btrim(incoming_reference), '[-._:/#]', '', 'g')) = v_ref;
    if found then
      return jsonb_build_object('ok', false, 'refusal', 'refund_already_recorded',
        'existing', atum_private.matrix_proton_topup_refund_json(v_refund),
        'hint', 'This incoming bank transfer was already refunded under the request shown. Never pay it twice; reuse that request ID to see it.');
    end if;
    if v_order.id is not null and p_received_vnd <> v_order.amount_vnd and p_wrong_amount_vnd is null then
      -- A typo here is paid out in full: an order-linked transfer is the order's amount
      -- unless the operator confirms, by naming it, that a different amount arrived.
      return jsonb_build_object('ok', false, 'refusal', 'refund_amount_mismatch',
        'order_amount_vnd', v_order.amount_vnd, 'received_vnd', p_received_vnd,
        'hint', 'The received amount differs from this order''s amount. Check the bank statement: if the order amount arrived, pass it as --received-vnd. Only if the person really transferred a different amount for this order, repeat that amount as --wrong-amount-vnd.');
    end if;
    if v_order.id is not null and p_wrong_amount_vnd is not null and p_received_vnd = v_order.amount_vnd then
      raise exception 'refund_invalid' using errcode = 'P0001';
    end if;
    if v_order.status in ('creating', 'pending') then
      -- PayOS may still confirm this payment and credit Protons: refunding now could
      -- pay the person twice. Only a settled order is refunded as a failed payment.
      return jsonb_build_object('ok', false, 'refusal', 'refund_order_not_reconciled', 'order_status', v_order.status,
        'hint', 'This order is still open at PayOS. Reconcile it first (docs/operations/proton-public-checkout.md: the person opens the order in the app, or the signed webhook arrives). If PayOS reports it paid, the Protons are credited and this is not a failed payment (offer an unused refund instead); once it is cancelled or expired, plan this refund again.');
    end if;
    v_plan := jsonb_build_object('category', p_category, 'request_id', p_request_id,
      'order_code', v_order.order_code, 'owner', v_order.owner, 'order_status', v_order.status,
      'order_amount_vnd', v_order.amount_vnd, 'wrong_amount', p_wrong_amount_vnd is not null,
      'incoming_reference', v_ref, 'refund_vnd', p_received_vnd,
      'protons_debited', 0,
      'check', case when v_order.status = 'paid'
        then 'This order is paid and credited: refund only a SECOND transfer. Its bank reference must not be the PayOS transaction that paid this order (docs/operations/store-refunds.md).'
        when v_order.id is null
        then 'No order code: first reconcile every creating/pending order of the sender (lookup), confirm in the PayOS dashboard that PayOS matched this reference to no payment link, and check the amount against the bank statement line (docs/operations/store-refunds.md).'
        else null end,
      'note', 'No Proton moves: Terms section 8 refunds the full amount of a transfer that did not credit Protons, was a duplicate or matched no order.');
    if not p_apply then
      return jsonb_build_object('ok', true, 'applied', false, 'plan', v_plan);
    end if;
    insert into atum_private.matrix_proton_topup_refunds
      (request_id, order_id, owner, order_status, category, actor, incoming_reference, wrong_amount, amount_vnd)
    values (p_request_id, v_order.id, v_order.owner, v_order.status, p_category, p_actor, v_ref,
      p_wrong_amount_vnd is not null, p_received_vnd)
    returning * into v_refund;
    return jsonb_build_object('ok', true, 'applied', true, 'replayed', false, 'plan', v_plan,
      'refund', atum_private.matrix_proton_topup_refund_json(v_refund));
  end if;

  if v_order.status <> 'paid' then
    return jsonb_build_object('ok', false, 'refusal', 'refund_order_not_paid', 'order_status', v_order.status,
      'hint', 'This order never credited Protons. If the person did transfer money for it, refund the transfer as category uncredited with the amount received, once PayOS has cancelled or expired the order.');
  end if;
  select * into v_refund from atum_private.matrix_proton_topup_refunds
    where order_id = v_order.id and category = 'uncredited' and order_status <> 'paid';
  if found then
    -- PayOS confirmed the payment after it was refunded as failed; record_payment
    -- credited nothing, so there are no Protons of this order to refund.
    return jsonb_build_object('ok', false, 'refusal', 'refund_already_recorded',
      'existing', atum_private.matrix_proton_topup_refund_json(v_refund),
      'hint', 'This order''s payment was refunded in full as a failed payment (shown); PayOS confirmed it later and no Protons were credited. Nothing more to refund.');
  end if;
  select * into v_refund from atum_private.matrix_proton_topup_refunds
    where order_id = v_order.id and category <> 'uncredited';
  if found then
    return jsonb_build_object('ok', false, 'refusal', 'refund_already_recorded',
      'existing', atum_private.matrix_proton_topup_refund_json(v_refund),
      'hint', 'This top-up was already refunded under the request shown. Reuse that request ID to see it; do not refund it twice.');
  end if;
  if p_category = 'unused' and v_order.paid_at < clock_timestamp() - interval '14 days' then
    return jsonb_build_object('ok', false, 'refusal', 'refund_window_closed', 'paid_at', v_order.paid_at,
      'hint', 'Terms section 8 allows unused-Proton refunds only within 14 days of the top-up. Use category closure only when Atum closed the account without good reason or stops the service (section 12).');
  end if;

  select * into v_topup from ledger.operations
    where kind = 'topup' and reference = 'matrix-payos:' || v_order.order_code::text;
  if not found then
    return jsonb_build_object('ok', false, 'refusal', 'refund_ledger_credit_missing',
      'hint', 'The order is paid but its ledger credit is missing. Stop and reconcile the order before any refund (check_invariants, statement).');
  end if;
  if exists (select 1 from ledger.operations where kind in ('reverse', 'claw_back') and reference = v_topup.id::text) then
    return jsonb_build_object('ok', false, 'refusal', 'refund_ledger_already_reversed',
      'hint', 'This top-up credit was already reversed in the ledger outside this tool. Reconcile it by hand; do not pay a second time.');
  end if;
  select * into v_promo from ledger.operations
    where kind = 'grant_promo' and idempotency_key = 'matrix-payos:promo:' || v_order.id::text;

  v_balances := ledger._balances(v_order.owner);
  -- The unused purchased Protons of this top-up, in whole Protons (1 VND each).
  v_unused := (least(v_order.paid_micro_protons, (v_balances ->> 'paid')::bigint) / micro) * micro;
  if v_promo.id is not null and not exists (select 1 from ledger.operations
      where kind in ('reverse', 'claw_back') and reference = v_promo.id::text) then
    v_promo_claw := least(v_order.bonus_micro_protons, (v_balances ->> 'promo')::bigint);
  end if;
  -- Bonus already used is deducted from a 14-day refund (Terms section 8).
  if p_category = 'unused' then
    v_used_bonus := v_order.bonus_micro_protons - v_promo_claw;
  end if;
  -- 1 VND per purchased Proton (0164's pack constraint) already keeps this at or below
  -- what was paid; the cap says so explicitly, in case a pack ever prices otherwise.
  v_vnd := least((v_unused - v_used_bonus) / micro, v_order.amount_vnd);

  v_plan := jsonb_build_object('category', p_category, 'request_id', p_request_id,
    'order_code', v_order.order_code, 'owner', v_order.owner, 'pack', v_order.pack_id,
    'paid_vnd', v_order.amount_vnd, 'paid_at', v_order.paid_at,
    'age_days', round((extract(epoch from clock_timestamp() - v_order.paid_at) / 86400)::numeric, 1),
    'purchased_micro_protons', v_order.paid_micro_protons, 'bonus_micro_protons', v_order.bonus_micro_protons,
    'balances_before', v_balances,
    'unused_paid_micro_protons', v_unused, 'promo_claw_back_micro_protons', v_promo_claw,
    'used_bonus_micro_protons', v_used_bonus, 'refund_vnd', greatest(v_vnd, 0),
    'partial', v_unused < v_order.paid_micro_protons);
  -- Protons in an open hold return to the account when it settles or releases, but
  -- a top-up is refunded once: refunding now would lose them. Wait for the hold.
  if (v_balances ->> 'held')::bigint > 0 then
    return jsonb_build_object('ok', false, 'refusal', 'refund_hold_open', 'plan', v_plan,
      'hint', 'The person has Protons in an open hold (a request or purchase in flight). A top-up is refunded once, so wait until the hold settles or is released (usually minutes), then plan this refund again.');
  end if;
  if v_vnd <= 0 or v_unused <= 0 then
    return jsonb_build_object('ok', false, 'refusal', 'refund_nothing_unspent', 'plan', v_plan,
      'hint', 'Nothing of this top-up is left to refund: its purchased Protons are spent (or the used bonus covers them). If a Store purchase or AI charge was our fault, give those Protons back first (refund-purchase), then plan this refund again.');
  end if;
  if not p_apply then
    return jsonb_build_object('ok', true, 'applied', false, 'plan', v_plan);
  end if;

  v_paid_op := ledger.claw_back(v_topup.id, v_unused, v_reason, p_actor, 'operator-refund:' || p_request_id || ':paid');
  if v_promo_claw > 0 then
    v_promo_op := ledger.claw_back(v_promo.id, v_promo_claw, v_reason, p_actor, 'operator-refund:' || p_request_id || ':promo');
  end if;
  insert into atum_private.matrix_proton_topup_refunds
    (request_id, order_id, owner, order_status, category, actor, refunded_paid_micro_protons, clawed_promo_micro_protons,
     used_bonus_micro_protons, amount_vnd, paid_claw_back, promo_claw_back)
  values (p_request_id, v_order.id, v_order.owner, v_order.status, p_category, p_actor, v_unused, v_promo_claw,
     v_used_bonus, v_vnd, (v_paid_op ->> 'operation')::uuid, (v_promo_op ->> 'operation')::uuid)
  returning * into v_refund;
  return jsonb_build_object('ok', true, 'applied', true, 'replayed', false, 'plan', v_plan,
    'refund', atum_private.matrix_proton_topup_refund_json(v_refund),
    'balances_after', ledger._balances(v_order.owner));
end $$;

-- Records the manual bank transfer of an applied refund. Idempotent by request and
-- bank reference; a different reference for a transferred refund is a conflict, and a
-- reference already recorded for another refund is refused (one outgoing transfer pays
-- one refund; the unique index backs this up).
create function atum.operator_topup_refund_transferred(p_request_id text, p_bank_reference text, p_actor text)
returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_refund atum_private.matrix_proton_topup_refunds;
  v_bank text := upper(btrim(p_bank_reference));
begin
  if p_request_id is null or p_request_id !~ '^[A-Za-z0-9][A-Za-z0-9._:-]{2,63}$'
    or v_bank is null or v_bank !~ '^[A-Za-z0-9][A-Za-z0-9._:/#-]{2,99}$'
    or p_actor is null or p_actor !~ '^[A-Za-z0-9._@:+/-]{1,128}$' then
    raise exception 'refund_invalid' using errcode = 'P0001';
  end if;
  select * into v_refund from atum_private.matrix_proton_topup_refunds where request_id = p_request_id for update;
  if not found then raise exception 'refund_not_found' using errcode = 'P0001'; end if;
  if v_refund.state = 'transferred' then
    if v_refund.bank_reference <> v_bank then
      raise exception 'refund_transfer_conflict' using errcode = 'P0001';
    end if;
    return jsonb_build_object('ok', true, 'replayed', true, 'refund', atum_private.matrix_proton_topup_refund_json(v_refund));
  end if;
  -- Two refunds recorded with one outgoing reference at once serialize here, so the
  -- second sees the first and is refused by name rather than by the index.
  perform pg_advisory_xact_lock(hashtextextended('matrix-proton-topup-refund-outgoing:' || v_bank, 161));
  if exists (select 1 from atum_private.matrix_proton_topup_refunds
             where bank_reference = v_bank and id <> v_refund.id) then
    raise exception 'refund_bank_reference_used' using errcode = 'P0001';
  end if;
  update atum_private.matrix_proton_topup_refunds
     set state = 'transferred', bank_reference = v_bank, transfer_actor = p_actor,
         transferred_at = clock_timestamp()
   where id = v_refund.id returning * into v_refund;
  return jsonb_build_object('ok', true, 'replayed', false, 'refund', atum_private.matrix_proton_topup_refund_json(v_refund));
end $$;


    revoke all on function ledger.claw_back(uuid,bigint,text,text,text),
      atum_private.matrix_proton_topup_refund_guard(),
      atum_private.matrix_proton_topup_refund_json(atum_private.matrix_proton_topup_refunds),
      atum.operator_topup_refund(bigint,text,text,text,bigint,text,boolean,bigint),
      atum.operator_topup_refund_transferred(text,text,text)
      from public,anon,authenticated,service_role,ledger_service;
    grant usage on schema atum to ledger_operator;
    grant execute on function atum.operator_topup_refund(bigint,text,text,text,bigint,text,boolean,bigint),
      atum.operator_topup_refund_transferred(text,text,text) to ledger_operator;
  end if;
end $held_refunds$;

create table atum_private.account_deletion_commerce_settings(
  singleton boolean primary key default true check(singleton),
  closeout_enabled boolean not null default false,
  updated_at timestamptz not null default clock_timestamp());
insert into atum_private.account_deletion_commerce_settings(singleton,closeout_enabled) values(true,false);
comment on column atum_private.account_deletion_commerce_settings.closeout_enabled is
  'D4 S6 closeout. Off by default; the release coordinator enables it after the disposable proof.';

create table atum_private.account_deletion_commerce_closeouts(
  request uuid primary key references atum_private.account_deletion_requests(id),
  principal uuid not null unique references atum.principals(id),
  state text not null check(state in ('refund_pending','ready','closed')),
  revision integer not null default 1 check(revision>0),
  apple_basis jsonb not null,
  payos_basis jsonb not null,
  closed_apple_basis jsonb,
  finalized_at timestamptz,
  legacy_retention jsonb,
  decision jsonb not null check(jsonb_typeof(decision)='object'),
  decided_by text not null,
  decided_at timestamptz not null default clock_timestamp(),
  wallet_disposition text check(wallet_disposition in ('zero','expired','debt_retained')),
  retained_debt_micro_protons bigint check(retained_debt_micro_protons>=0),
  closed_balances jsonb,
  legacy_evidence_digest text check(legacy_evidence_digest ~ '^[0-9a-f]{64}$'),
  closed_by text,
  closed_at timestamptz,
  check((state='closed')=(closed_at is not null)),
  check(state<>'closed' or (wallet_disposition is not null and retained_debt_micro_protons is not null
    and closed_balances is not null and legacy_evidence_digest is not null and closed_by is not null))
);
comment on column atum_private.account_deletion_commerce_closeouts.legacy_evidence_digest is
  'SHA-256 of the restricted record covering Medusa customer anonymisation or absence and reconciled legacy orders.';

-- Keep superseded lines when a new Apple refund cycle or PayOS payment
-- invalidates the decision. Each disposition names its existing authority.
create table atum_private.account_deletion_commerce_refunds(
  request uuid not null references atum_private.account_deletion_commerce_closeouts(request),
  revision integer not null check(revision>0),
  refund_key text not null,
  source text not null check(source in ('apple','payos','other_paid')),
  environment text,
  transaction_id text,
  payos_order uuid references atum_private.matrix_proton_topup_orders(id),
  payos_topup uuid references ledger.operations(id),
  payos_refund uuid unique references atum_private.matrix_proton_topup_refunds(id),
  apple_settlement jsonb,
  unspent_micro_protons bigint not null check(unspent_micro_protons>0),
  settled_micro_protons bigint check(settled_micro_protons between 0 and unspent_micro_protons),
  outcome text check(outcome in ('apple_refunded','apple_refund_declined','support_refunded',
    'support_refund_declined','refund_not_requested')),
  evidence_digest text check(evidence_digest ~ '^[0-9a-f]{64}$'),
  resolved_by text,
  resolved_at timestamptz,
  primary key(request,revision,refund_key),
  foreign key(environment,transaction_id) references atum_private.apple_transactions(environment,transaction_id),
  check((source='apple')=(environment is not null and transaction_id is not null)),
  check(source<>'apple' or (environment='production' and refund_key='apple:production:'||transaction_id)),
  check((source='payos')=(payos_order is not null and payos_topup is not null)),
  check(source<>'payos' or refund_key='payos:'||payos_order::text),
  check(source<>'other_paid' or refund_key='other_paid'),
  check((outcome is not distinct from 'support_refunded')=(payos_refund is not null)),
  check((source='apple' and outcome is not null)=(apple_settlement is not null)),
  check((outcome is null)=(evidence_digest is null) and (outcome is null)=(resolved_at is null)
    and (outcome is null)=(resolved_by is null) and (outcome is null)=(settled_micro_protons is null))
);
comment on column atum_private.account_deletion_commerce_refunds.evidence_digest is
  'SHA-256 of the restricted record: Apple settlement and any remainder decision, or support settlement.';

-- Every expiry is its own balanced ledger operation into the closure sink.
create table atum_private.account_deletion_commerce_expiries(
  operation uuid primary key references ledger.operations(id),
  request uuid not null references atum_private.account_deletion_commerce_closeouts(request),
  paid_micro_protons bigint not null check(paid_micro_protons>=0),
  promo_micro_protons bigint not null check(promo_micro_protons>=0),
  expired_at timestamptz not null default clock_timestamp(),
  check(paid_micro_protons+promo_micro_protons>0)
);

alter table atum_private.account_deletion_commerce_settings enable row level security;
alter table atum_private.account_deletion_commerce_closeouts enable row level security;
alter table atum_private.account_deletion_commerce_refunds enable row level security;
alter table atum_private.account_deletion_commerce_expiries enable row level security;
revoke all on atum_private.account_deletion_commerce_settings,atum_private.account_deletion_commerce_closeouts,
  atum_private.account_deletion_commerce_refunds,atum_private.account_deletion_commerce_expiries
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress,
  account_deletion_operator,account_deletion_verifier,account_deletion_runner;

-- The decision. Apple Production credits are the only App Store purchases that
-- reach the paid bucket (0570 ledger.topup_apple). Allocate the remaining paid
-- balance to them newest first; the rest of the paid balance is other paid
-- (payOS). Sandbox credits are promo and never refundable.
create function atum_private.account_deletion_refund_decision(p_principal uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  with b as (select ledger._balances(p_principal) v),
  credits as (
    select t.environment,t.transaction_id,t.purchase_date,
      greatest(coalesce(t.paid_micro_protons,0)-t.refund_paid_micro_protons,0)::bigint net
    from atum_private.apple_transactions t
    where t.owner=p_principal and t.environment='production' and t.state in ('credited','revoked') and t.paid_operation is not null),
  ordered as (
    select c.*,(sum(c.net) over (order by c.purchase_date desc nulls last,c.transaction_id desc
      rows between unbounded preceding and current row))::bigint cum
    from credits c where c.net>0),
  alloc as (
    select o.transaction_id,o.purchase_date,o.net,
      greatest(0,least(o.net,greatest((b.v->>'paid')::bigint,0)-(o.cum-o.net)))::bigint unspent
    from ordered o cross join b),
  totals as (
    select greatest((b.v->>'paid')::bigint,0) paid,
      coalesce((select sum(unspent) from alloc),0)::bigint apple from b)
  select jsonb_build_object('schemaVersion',1,'balances',b.v,
    'apple',coalesce((select jsonb_agg(jsonb_build_object('environment','production',
        'transactionId',a.transaction_id,'purchasedAt',a.purchase_date,
        'creditedPaidMicroProtons',a.net,'unspentPaidMicroProtons',a.unspent)
        order by a.purchase_date desc nulls last,a.transaction_id desc)
      from alloc a where a.unspent>0),'[]'::jsonb),
    'appleUnspentMicroProtons',t.apple,
    'otherPaidUnspentMicroProtons',t.paid-t.apple,
    'promoExpiresMicroProtons',greatest((b.v->>'promo')::bigint,0),
    'refundEligible',t.paid>0)
  from b cross join totals t
$$;

-- Same contract keys as 0561; the boolean now comes from the decision.
create or replace function atum_private.account_deletion_protons(p_principal uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('availableMicroProtons',greatest((d#>>'{balances,available}')::bigint,0),
    'refundEligible',(d->>'refundEligible')::boolean)
  from (select atum_private.account_deletion_refund_decision(p_principal) d) x
$$;

-- Take the same order locks as PayOS support and the same principal/transaction
-- locks as Apple credit and refund. Include the closure sink in the sorted
-- wallet lock set when it may receive an expiry.
create function atum_private.account_deletion_commerce_lock(p_principal uuid,p_expiry boolean default false)
returns void language plpgsql set search_path=pg_catalog,pg_temp as $$
declare ids text[];
begin
  perform pg_advisory_xact_lock(hashtextextended('matrix-proton-topup:'||p_principal::text,161));
  perform 1 from atum_private.matrix_proton_topup_orders where owner=p_principal order by id for update;
  perform 1 from atum.principals where id=p_principal for no key update;
  perform 1 from atum_private.apple_transactions where owner=p_principal
    order by environment,transaction_id for update;
  select ledger._ids(a) into ids from ledger.principal_accounts a where a.principal=p_principal;
  if ids is not null then
    if p_expiry then ids:=array_append(ids,ledger._system('account_closure')); end if;
    perform ledger._lock(ids);
  end if;
end $$;

-- Apple receipts give the signed net paid debit. Also bind the cycle and both
-- adjustment counts so reversal and re-refund for the same amount is a change.
create function atum_private.account_deletion_apple_basis(p_principal uuid) returns jsonb
language sql stable set search_path=pg_catalog,pg_temp as $$
  select coalesce(jsonb_object_agg('apple:'||t.environment||':'||t.transaction_id,
    jsonb_build_object('netPaid',coalesce(n.paid,0),'reversal',extract(epoch from t.reversal_event_at),
      'refundCount',t.refund_count,'reinstateCount',t.reinstate_count,'receipt',r.operation)), '{}'::jsonb)
  from atum_private.apple_transactions t
  left join ledger.principal_accounts w on w.principal=t.owner
  left join lateral (
    select sum(o.amount)::bigint paid from atum_private.apple_refund_outstanding(t.environment,t.transaction_id) o
    where o.account=w.paid
  ) n on true
  left join atum_private.apple_refund_adjustments r on r.environment=t.environment
    and r.transaction_id=t.transaction_id and r.action='refund' and r.ordinal=t.refund_count
  where t.owner=p_principal and (t.paid_operation is not null or t.sandbox_operation is not null)
$$;

create function atum_private.account_deletion_payos_basis(p_principal uuid) returns jsonb
language sql stable set search_path=pg_catalog,pg_temp as $$
  select coalesce(jsonb_object_agg(id,status),'{}'::jsonb)
  from atum_private.matrix_proton_topup_orders where owner=p_principal
$$;

-- A current top-up's remaining share of the paid balance, after allocating
-- Apple first. Only whole Protons can be refunded through 0190.
create function atum_private.account_deletion_payos_alloc(p_principal uuid,p_remaining bigint)
returns table(order_id uuid,topup uuid,unspent bigint)
language sql stable set search_path=pg_catalog,pg_temp as $$
  with credits as (
    select o.id,o.paid_at,o.paid_micro_protons,t.id credit,
      coalesce(sum(o.paid_micro_protons) over (order by o.paid_at desc nulls last,o.id
        rows between unbounded preceding and 1 preceding),0)::bigint prior
    from atum_private.matrix_proton_topup_orders o
    join ledger.operations t on t.kind='topup' and t.principal=o.owner
      and t.reference='matrix-payos:'||o.order_code::text and t.idempotency_key='matrix-payos:paid:'||o.id::text
    where o.owner=p_principal and o.status='paid' and o.payee_kind='human'
      and not exists(select 1 from ledger.operations x where x.kind in ('reverse','claw_back') and x.reference=t.id::text))
  select id,credit,greatest(0,least(paid_micro_protons,p_remaining-prior))/1000000*1000000 from credits
$$;

-- Unresolved commerce: the 0561 blockers plus everything the closeout cannot
-- settle by itself. Any entry blocks decide, close and S6.
create function atum_private.account_deletion_commerce_unresolved(p_request uuid) returns text[]
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  with r as (select principal from atum_private.account_deletion_requests where id=p_request),
  legacy as (select b.auth_user from atum_private.account_deletion_legacy_bindings b where b.request=p_request)
  select array(select code from (
    select x.value code from r
      cross join lateral jsonb_array_elements_text(atum_private.account_deletion_blockers(r.principal)) x(value)
    union all select 'hold_open' from r where exists(select 1 from ledger.holds h
      where h.principal=r.principal and h.state='open')
    union all select 'earned_balance' from r where (ledger._balances(r.principal)->>'earned')::bigint<>0
    union all select 'apple_reconciliation_required' from r where exists(select 1 from atum_private.apple_transactions t
      where t.owner=r.principal and (t.state in ('received','needs_support') or t.support_reason is not null))
    union all select 'payos_order_open' from r where exists(select 1 from atum_private.matrix_proton_topup_orders o
      where o.owner=r.principal and o.status in ('creating','pending'))
    union all select 'payos_refund_awaiting_transfer' from r where exists(
      select 1 from atum_private.matrix_proton_topup_refunds f
      where f.owner=r.principal and f.state='awaiting_transfer')
    union all select 'legacy_identity_unverified' where not exists(select 1 from legacy)
    union all select 'legacy_order_open' from legacy l where exists(select 1 from atum_private.proton_orders o
      where o.user_id=l.auth_user and o.status in ('creating','pending'))
    union all select 'legacy_wallet_balance' from legacy l where exists(select 1 from atum_private.proton_wallets w
      where w.user_id=l.auth_user and w.balance_protons<>0)
  ) u order by code)
$$;

create function atum_private.account_deletion_commerce_enabled() returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not coalesce((select closeout_enabled from atum_private.account_deletion_commerce_settings where singleton for share),false) then
    raise exception 'account_deletion_commerce_closeout_disabled' using errcode='PT409';
  end if;
end $$;

create function atum_private.account_deletion_commerce_json(p_request uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('schemaVersion',1,'requestId',c.request,'state',c.state,'revision',c.revision,'decision',c.decision,
    'walletDisposition',c.wallet_disposition,'retainedDebtMicroProtons',c.retained_debt_micro_protons,
    'refunds',coalesce((select jsonb_agg(jsonb_build_object('refundKey',f.refund_key,'source',f.source,
        'unspentMicroProtons',f.unspent_micro_protons,'outcome',f.outcome,'resolvedAt',f.resolved_at,
        'orderId',f.payos_order,'orderCode',o.order_code,'payosRefundId',f.payos_refund,
        'settledMicroProtons',f.settled_micro_protons,
        'remainderMicroProtons',f.unspent_micro_protons-coalesce(f.settled_micro_protons,0))
        order by f.refund_key) from atum_private.account_deletion_commerce_refunds f
        left join atum_private.matrix_proton_topup_orders o on o.id=f.payos_order
        where f.request=c.request and f.revision=c.revision),'[]'::jsonb),
    'expiries',coalesce((select jsonb_agg(jsonb_build_object('operation',e.operation,
        'paidMicroProtons',e.paid_micro_protons,'promoMicroProtons',e.promo_micro_protons)
        order by e.expired_at,e.operation) from atum_private.account_deletion_commerce_expiries e
        where e.request=c.request),'[]'::jsonb),
    'closedAt',c.closed_at,'legacyRetention',c.legacy_retention,'finalizedAt',c.finalized_at)
  from atum_private.account_deletion_commerce_closeouts c where c.request=p_request
$$;

-- The close snapshot covers transactions with no refund line too, including
-- credits already fully refunded before the decision and sandbox promo.
create function atum_private.account_deletion_commerce_stale(
  c atum_private.account_deletion_commerce_closeouts,current_apple jsonb
) returns boolean language sql stable set search_path=pg_catalog,pg_temp as $$
  with lines as (
    select f.refund_key,f.apple_settlement from atum_private.account_deletion_commerce_refunds f
    where f.request=c.request and f.revision=c.revision and f.source='apple'),
  represented as (select array(select refund_key from lines) keys)
  select c.payos_basis is distinct from atum_private.account_deletion_payos_basis(c.principal)
    or case when c.state='closed' then c.closed_apple_basis is distinct from current_apple
      else (c.apple_basis-keys) is distinct from (current_apple-keys)
        or exists(select 1 from lines where
          (c.apple_basis->refund_key->'reversal') is distinct from (current_apple->refund_key->'reversal')
          or (apple_settlement is not null and apple_settlement is distinct from current_apple->refund_key))
      end from represented
$$;

-- An unresolved payOS line whose allocation is larger than the paid balance can
-- now cover (spend or an Apple refund after the decision). The support RPC refuses
-- such a line rather than refunding a clamped, partial amount, so the decision must
-- be refreshable even though no order or Apple basis changed.
create function atum_private.account_deletion_payos_shrunk(c atum_private.account_deletion_commerce_closeouts)
returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.account_deletion_commerce_refunds f
    where f.request=c.request and f.revision=c.revision and f.source='payos' and f.outcome is null
      and f.unspent_micro_protons>coalesce((select a.unspent from atum_private.account_deletion_payos_alloc(c.principal,
        (atum_private.account_deletion_refund_decision(c.principal)->>'otherPaidUnspentMicroProtons')::bigint) a
        where a.order_id=f.payos_order),0))
$$;

-- Step 1. Take an initial decision during S6, or explicitly refresh a stale
-- decision during S6 or before S10. Old dispositions and expiry receipts stay.
create function atum_private.account_deletion_operator_commerce_decide(p_request uuid,p_operator text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p uuid; d jsonb; unresolved text[]; a jsonb; c atum_private.account_deletion_commerce_closeouts;
  next_revision integer; other_paid bigint;
begin
  perform atum_private.account_deletion_commerce_enabled();
  p:=atum_private.account_deletion_validate(p_request,p_operator);
  select * into c from atum_private.account_deletion_commerce_closeouts where request=p_request for update;
  if not exists(select 1 from atum_private.account_deletion_steps
      where request=p_request and system='commerce' and (state='running' or (state='done' and c.request is not null))) then
    raise exception 'account_deletion_commerce_not_running' using errcode='PT409';
  end if;
  perform atum_private.account_deletion_commerce_lock(p);
  a:=atum_private.account_deletion_apple_basis(p);
  if c.request is not null and not atum_private.account_deletion_commerce_stale(c,a)
    and not coalesce(atum_private.account_deletion_payos_shrunk(c),false) then
    return atum_private.account_deletion_commerce_json(p_request);
  end if;
  unresolved:=atum_private.account_deletion_commerce_unresolved(p_request);
  if cardinality(unresolved)>0 then
    raise exception 'account_deletion_commerce_unresolved' using errcode='PT409',detail=array_to_string(unresolved,',');
  end if;
  if exists(select 1 from atum_private.account_deletion_commerce_refunds f
    join atum_private.matrix_proton_topup_refunds r on r.order_id=f.payos_order and r.category<>'uncredited'
    where f.request=p_request and f.revision=c.revision and f.outcome is null) then
    raise exception 'account_deletion_commerce_refund_pending' using errcode='PT409';
  end if;
  d:=atum_private.account_deletion_refund_decision(p);
  next_revision:=coalesce(c.revision,0)+1;
  other_paid:=(d->>'otherPaidUnspentMicroProtons')::bigint;
  insert into atum_private.account_deletion_commerce_closeouts(request,principal,revision,state,decision,
      apple_basis,payos_basis,decided_by)
    values(p_request,p,next_revision,case when (d->>'refundEligible')::boolean then 'refund_pending' else 'ready' end,
      d,a,atum_private.account_deletion_payos_basis(p),p_operator)
    on conflict(request) do update set revision=excluded.revision,state=excluded.state,decision=excluded.decision,
      apple_basis=excluded.apple_basis,payos_basis=excluded.payos_basis,decided_by=excluded.decided_by,
      decided_at=excluded.decided_at,closed_at=null,closed_by=null,closed_apple_basis=null,
      closed_balances=null,wallet_disposition=null,retained_debt_micro_protons=null,
      legacy_evidence_digest=null;
  insert into atum_private.account_deletion_commerce_refunds(request,revision,refund_key,source,environment,transaction_id,
      unspent_micro_protons)
    select p_request,next_revision,'apple:production:'||(x->>'transactionId'),'apple','production',x->>'transactionId',
      (x->>'unspentPaidMicroProtons')::bigint from jsonb_array_elements(d->'apple') x;
  insert into atum_private.account_deletion_commerce_refunds(request,revision,refund_key,source,payos_order,payos_topup,
      unspent_micro_protons)
    select p_request,next_revision,'payos:'||o.order_id::text,'payos',o.order_id,o.topup,o.unspent
    from atum_private.account_deletion_payos_alloc(p,other_paid) o where o.unspent>0;
  other_paid:=other_paid-coalesce((select sum(unspent_micro_protons) from atum_private.account_deletion_commerce_refunds
    where request=p_request and revision=next_revision and source='payos'),0)::bigint;
  if other_paid>0 then
    insert into atum_private.account_deletion_commerce_refunds(request,revision,refund_key,source,unspent_micro_protons)
      values(p_request,next_revision,'other_paid','other_paid',other_paid);
  end if;
  return atum_private.account_deletion_commerce_json(p_request);
end $$;

create function atum_private.account_deletion_commerce_has_decision(p_principal uuid) returns boolean
language sql stable set search_path=pg_catalog,pg_temp as $$
  select (select closeout_enabled from atum_private.account_deletion_commerce_settings where singleton)
    and exists(select 1 from atum_private.account_deletion_commerce_closeouts where principal=p_principal)
$$;

-- Apply only the amount allocated to this order by the current D4 decision.
-- Ordinary support keeps 0190's policy. On the held lineage, the new RPC
-- remains dormant while D4 is off. Existing transfer receipts can still settle.
do $support$
declare body text; marker text;
begin
  body:=pg_get_functiondef(
    'atum.operator_topup_refund(bigint,text,text,text,bigint,text,boolean,bigint)'::regprocedure);
  marker:='  if v_promo.id is not null and not exists';
  if length(body)-length(replace(body,marker,''))<>length(marker) then
    raise exception '0587 support allocation predecessor drift';
  end if;
  execute replace(body,marker,'  if atum_private.account_deletion_commerce_has_decision(v_order.owner) then
    declare v_alloc bigint; begin
      select f.unspent_micro_protons into v_alloc
        from atum_private.account_deletion_commerce_closeouts c
        join atum_private.account_deletion_commerce_refunds f on f.request=c.request and f.revision=c.revision
        where c.principal=v_order.owner and c.state<>''closed'' and f.payos_order=v_order.id and f.outcome is null;
      -- A clamped partial refund could never match the decision line. Refuse
      -- before any ledger effect; the operator refreshes the decision first.
      if v_alloc is not null and v_unused<v_alloc then
        return jsonb_build_object(''ok'',false,''refusal'',''refund_decision_stale'',
          ''hint'',''The paid balance no longer covers the amount the account-deletion decision allocated to this order. Refresh the decision, then plan this refund again.'');
      end if;
      v_unused:=least(v_unused,coalesce(v_alloc,0));
    end;
  end if;
'||marker);
end $support$;

-- No independent receipt path: the order's single 0190 paid refund must be
-- transferred and its exact clawback must debit the original top-up credit.
create function atum_private.account_deletion_payos_receipt(
  p_principal uuid,f atum_private.account_deletion_commerce_refunds
) returns uuid language sql stable set search_path=pg_catalog,pg_temp as $$
  select r.id
  from atum_private.matrix_proton_topup_refunds r
  join atum_private.matrix_proton_topup_orders o on o.id=r.order_id and o.owner=p_principal and o.status='paid'
  join ledger.operations b on b.id=r.paid_claw_back and b.kind='claw_back' and b.principal=p_principal
    and b.reference=f.payos_topup::text
  join ledger.principal_accounts w on w.principal=p_principal
  where r.order_id=f.payos_order and r.owner=p_principal and r.category in ('unused','closure')
    and r.state='transferred' and r.refunded_paid_micro_protons=f.unspent_micro_protons
    and (select sum(t.amount) from ledger.pgledger_transfers t
      where t.metadata->>'operation'=b.id::text and t.from_account_id=w.paid
        and t.to_account_id=ledger._system('topup'))=f.unspent_micro_protons
$$;

-- Step 2. Record settlement, and explicitly dispose of any remaining Apple
-- value. A partial debit alone never resolves the line as apple_refunded.
create function atum_private.account_deletion_operator_commerce_refund(
  p_request uuid,p_operator text,p_refund_key text,p_outcome text,p_evidence_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p uuid; c atum_private.account_deletion_commerce_closeouts;
  f atum_private.account_deletion_commerce_refunds; a jsonb; payos_receipt uuid; settled bigint:=0;
begin
  perform atum_private.account_deletion_commerce_enabled();
  p:=atum_private.account_deletion_validate(p_request,p_operator);
  if p_evidence_digest is null or p_evidence_digest !~ '^[0-9a-f]{64}$' then
    raise exception 'account_deletion_commerce_evidence_required' using errcode='22023';
  end if;
  select * into c from atum_private.account_deletion_commerce_closeouts where request=p_request for update;
  if not found then raise exception 'account_deletion_commerce_undecided' using errcode='PT409'; end if;
  select * into f from atum_private.account_deletion_commerce_refunds
    where request=p_request and revision=c.revision and refund_key=p_refund_key for update;
  if not found then raise exception 'account_deletion_commerce_unknown_refund' using errcode='22023'; end if;
  perform atum_private.account_deletion_commerce_lock(p);
  if f.source='apple' then
    a:=atum_private.account_deletion_apple_basis(p)->f.refund_key;
    if a is null or (a->'reversal') is distinct from (c.apple_basis->f.refund_key->'reversal')
      or (f.outcome is not null and f.apple_settlement is distinct from a) then
      raise exception 'account_deletion_commerce_decision_stale' using errcode='PT409';
    end if;
  end if;
  if f.outcome is not null then
    if f.outcome=p_outcome and f.evidence_digest=p_evidence_digest then
      return atum_private.account_deletion_commerce_json(p_request);
    end if;
    raise exception 'account_deletion_commerce_refund_conflict' using errcode='PT409';
  end if;
  if c.state='closed' then raise exception 'account_deletion_commerce_closed' using errcode='PT409'; end if;
  if f.source='apple' then
    settled:=least(f.unspent_micro_protons,greatest((a->>'netPaid')::bigint
      -(c.apple_basis->f.refund_key->>'netPaid')::bigint,0));
    if p_outcome is null or p_outcome not in ('apple_refunded','apple_refund_declined','refund_not_requested')
      or (p_outcome='apple_refunded')<>(settled=f.unspent_micro_protons)
      or not exists(select 1 from atum_private.apple_transactions t where t.environment=f.environment
        and t.transaction_id=f.transaction_id and t.state in ('credited','revoked') and t.support_reason is null) then
      raise exception 'account_deletion_commerce_refund_unverified' using errcode='PT409';
    end if;
  elsif p_outcome='support_refunded' and f.source='payos' then
    payos_receipt:=atum_private.account_deletion_payos_receipt(p,f);
    if payos_receipt is null then
      raise exception 'account_deletion_commerce_refund_unverified' using errcode='PT409';
    end if;
    settled:=f.unspent_micro_protons;
  elsif p_outcome is null or p_outcome not in ('support_refund_declined','refund_not_requested')
    or exists(select 1 from atum_private.matrix_proton_topup_refunds r
      where r.order_id=f.payos_order and r.category<>'uncredited') then
    raise exception 'account_deletion_commerce_refund_unverified' using errcode='PT409';
  end if;
  update atum_private.account_deletion_commerce_refunds set outcome=p_outcome,evidence_digest=p_evidence_digest,
    resolved_by=p_operator,resolved_at=clock_timestamp(),apple_settlement=a,payos_refund=payos_receipt,
    settled_micro_protons=settled where request=p_request and revision=c.revision and refund_key=p_refund_key;
  if not exists(select 1 from atum_private.account_deletion_commerce_refunds
      where request=p_request and revision=c.revision and outcome is null) then
    update atum_private.account_deletion_commerce_closeouts set state='ready' where request=p_request;
  end if;
  return atum_private.account_deletion_commerce_json(p_request);
end $$;

-- Step 3. Expire remaining value only against the current dispositions, and
-- retain any net debt as accounting evidence.
create function atum_private.account_deletion_operator_commerce_close(
  p_request uuid,p_operator text,p_legacy_evidence_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p uuid; c atum_private.account_deletion_commerce_closeouts; a ledger.principal_accounts;
  unresolved text[]; b jsonb; paid bigint; promo bigint; total bigint; take_paid bigint:=0; take_promo bigint:=0;
  op uuid; ref text; sink text; current_apple jsonb;
begin
  perform atum_private.account_deletion_commerce_enabled();
  p:=atum_private.account_deletion_validate(p_request,p_operator);
  if p_legacy_evidence_digest is null or p_legacy_evidence_digest !~ '^[0-9a-f]{64}$' then
    raise exception 'account_deletion_commerce_evidence_required' using errcode='22023';
  end if;
  select * into c from atum_private.account_deletion_commerce_closeouts where request=p_request for update;
  if not found then raise exception 'account_deletion_commerce_undecided' using errcode='PT409'; end if;
  if c.legacy_evidence_digest is not null and c.legacy_evidence_digest<>p_legacy_evidence_digest then
    raise exception 'account_deletion_commerce_closeout_conflict' using errcode='PT409';
  end if;
  if c.state='refund_pending' or exists(select 1 from atum_private.account_deletion_commerce_refunds
      where request=p_request and revision=c.revision and outcome is null) then
    raise exception 'account_deletion_commerce_refund_pending' using errcode='PT409';
  end if;
  perform atum_private.account_deletion_commerce_lock(p,true);
  current_apple:=atum_private.account_deletion_apple_basis(p);
  if atum_private.account_deletion_commerce_stale(c,current_apple) then
    raise exception 'account_deletion_commerce_decision_stale' using errcode='PT409';
  end if;
  select * into a from ledger.principal_accounts where principal=p;
  unresolved:=atum_private.account_deletion_commerce_unresolved(p_request);
  if cardinality(unresolved)>0 then
    raise exception 'account_deletion_commerce_unresolved' using errcode='PT409',detail=array_to_string(unresolved,',');
  end if;
  b:=ledger._balances(p);
  paid:=(b->>'paid')::bigint; promo:=(b->>'promo')::bigint;
  total:=paid+promo; -- earned is zero: unresolved otherwise.
  if total>0 then
    take_promo:=least(greatest(promo,0),total);
    take_paid:=least(greatest(paid,0),total-take_promo);
    op:=gen_random_uuid();
    ref:='account-deletion:'||p_request::text||':'||
      ((select count(*) from atum_private.account_deletion_commerce_expiries where request=p_request)+1)::text;
    sink:=ledger._system('account_closure');
    perform ledger._move(op,'account_closure',ref,
      array[ledger._tr(a.promo,sink,take_promo),ledger._tr(a.paid,sink,take_paid)]);
    perform ledger._record(op,'account_closure',ref,
      ledger._fingerprint(jsonb_build_array('account_closure',p,take_paid,take_promo,ref)),p,ref,
      jsonb_build_object('operation',op,'kind','account_closure','principal',p,'reference',ref,
        'paid',take_paid,'promo',take_promo,'balances',ledger._balances(p)));
    insert into atum_private.account_deletion_commerce_expiries(operation,request,paid_micro_protons,promo_micro_protons)
      values(op,p_request,take_paid,take_promo);
  end if;
  if c.state<>'closed' or c.closed_balances is distinct from ledger._balances(p) then
    b:=ledger._balances(p);
    update atum_private.account_deletion_commerce_closeouts set state='closed',
      wallet_disposition=case when op is not null then 'expired'
        when (b->>'available')::bigint<0 then 'debt_retained' else 'zero' end,
      retained_debt_micro_protons=greatest(-(b->>'available')::bigint,0),
      closed_balances=b,closed_apple_basis=current_apple,legacy_evidence_digest=p_legacy_evidence_digest,
      closed_by=p_operator,closed_at=clock_timestamp()
      where request=p_request;
  end if;
  return atum_private.account_deletion_commerce_json(p_request);
end $$;

-- S6 and S10 use the same locked verification. Hold these locks through
-- S10's Apple token tombstone and terminal request transition.
create function atum_private.account_deletion_commerce_closeout_verified(
  p_request uuid,p_principal uuid,p_note text
) returns boolean
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare c atum_private.account_deletion_commerce_closeouts;
begin
  if p_note is distinct from 'commerce_closeout_verified' or not coalesce((select closeout_enabled
    from atum_private.account_deletion_commerce_settings where singleton for share),false) then
    return false;
  end if;
  select * into c from atum_private.account_deletion_commerce_closeouts
    where request=p_request and principal=p_principal and state='closed' for update;
  if not found then return false; end if;
  perform atum_private.account_deletion_commerce_lock(p_principal);
  return not atum_private.account_deletion_commerce_stale(c,atum_private.account_deletion_apple_basis(p_principal))
    and not exists(select 1 from atum_private.account_deletion_commerce_refunds
      where request=p_request and revision=c.revision and outcome is null)
    and c.closed_balances=ledger._balances(p_principal)
    and (c.closed_balances->>'available')::bigint<=0
    and cardinality(atum_private.account_deletion_commerce_unresolved(p_request))=0;
end $$;

-- Retain financial history with an opaque wallet UUID after S10. Live rows
-- still have the 0106 Auth FK. The ledger cascade changes attribution only,
-- preserving the wallet/order relationship, amounts and append-only guard.
alter table atum_private.proton_wallets
  add column deletion_detached boolean not null default false,
  add column auth_user_id uuid generated always as
    (case when not deletion_detached then user_id end) stored,
  add constraint proton_wallets_auth_user_id_fkey foreign key(auth_user_id) references auth.users(id),
  add constraint proton_wallets_detached_spent check(not deletion_detached or balance_protons=0),
  drop constraint proton_wallets_user_id_fkey;
alter table atum_private.proton_orders
  add column deletion_detached boolean not null default false,
  add column auth_user_id uuid generated always as
    (case when not deletion_detached then user_id end) stored,
  add constraint proton_orders_auth_user_id_fkey foreign key(auth_user_id) references auth.users(id),
  add constraint proton_orders_detached_terminal check(not deletion_detached or status in ('paid','cancelled','expired')),
  drop constraint proton_orders_user_id_fkey;
create index proton_wallets_auth_user on atum_private.proton_wallets(auth_user_id) where auth_user_id is not null;
create index proton_orders_auth_user on atum_private.proton_orders(auth_user_id) where auth_user_id is not null;
alter table atum_private.proton_ledger
  drop constraint proton_ledger_user_id_fkey,
  add constraint proton_ledger_user_id_fkey foreign key(user_id)
    references atum_private.proton_wallets(user_id) on update cascade;
create index proton_ledger_wallet on atum_private.proton_ledger(user_id);

-- The 0109 and 0115 evidence tables also reference proton_wallets(user_id) with
-- NO ACTION, so re-keying a legacy wallet in S10 would otherwise fail with 23503
-- for any wallet that has a trial grant, hold, spend, refund or reward row. Give
-- every such FK the same ON UPDATE CASCADE and the same narrow guard as the
-- ledger. An FK to the wallet that is neither handled here nor already cascading
-- fails the migration instead of S10.
do $children$
declare fk record;
begin
  for fk in select c.conrelid, c.conrelid::regclass::text tbl, c.conname from pg_constraint c
    where c.contype='f' and c.confrelid='atum_private.proton_wallets'::regclass and c.confupdtype<>'c' loop
    if fk.conrelid<>all(array['atum_private.proton_trial_grants'::regclass,
        'atum_private.proton_usage_holds'::regclass,'atum_private.proton_spend_events'::regclass,
        'atum_private.proton_spend_refunds'::regclass,'atum_private.proton_reward_events'::regclass]) then
      raise exception '0587 unexpected foreign key % on % to proton_wallets',fk.conname,fk.tbl;
    end if;
    execute format('alter table %s drop constraint %I,
      add constraint %I foreign key(user_id) references atum_private.proton_wallets(user_id) on update cascade',
      fk.tbl,fk.conname,fk.conname);
  end loop;
end $children$;

-- Append-only wallet evidence. The only permitted update is the nested FK
-- cascade that follows S10 detaching the wallet; every column except user_id
-- must be unchanged. A direct update or any delete is still refused.
create function atum_private.account_deletion_legacy_wallet_child_guard() returns trigger
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  if tg_op='UPDATE' and pg_trigger_depth()>1 and new.user_id is distinct from old.user_id
    and (to_jsonb(new)-'user_id')=(to_jsonb(old)-'user_id')
    and exists(select 1 from atum_private.proton_wallets w
      where w.user_id=new.user_id and w.deletion_detached) then
    return new;
  end if;
  raise exception 'action_evidence_is_append_only' using errcode='22023';
end $$;
create or replace trigger proton_trial_grants_append_only before update or delete on atum_private.proton_trial_grants
  for each row execute function atum_private.account_deletion_legacy_wallet_child_guard();
create or replace trigger proton_spend_events_append_only before update or delete on atum_private.proton_spend_events
  for each row execute function atum_private.account_deletion_legacy_wallet_child_guard();
create or replace trigger proton_spend_refunds_append_only before update or delete on atum_private.proton_spend_refunds
  for each row execute function atum_private.account_deletion_legacy_wallet_child_guard();
create or replace trigger proton_reward_events_append_only before update or delete on atum_private.proton_reward_events
  for each row execute function atum_private.account_deletion_legacy_wallet_child_guard();

-- 0109's hold guard keeps the price snapshot immutable but lets held_protons
-- settle. Add the same nested, detached-wallet user_id exception.
create or replace function atum_private.guard_proton_hold_snapshot()
returns trigger language plpgsql set search_path='' as $$
begin
  if tg_op='DELETE' then
    raise exception 'proton_price_snapshot_immutable' using errcode='22023';
  end if;
  if (to_jsonb(new)-'held_protons') is distinct from (to_jsonb(old)-'held_protons')
    and not (pg_trigger_depth()>1 and new.user_id is distinct from old.user_id
      and (to_jsonb(new)-'held_protons'-'user_id')=(to_jsonb(old)-'held_protons'-'user_id')
      and exists(select 1 from atum_private.proton_wallets w
        where w.user_id=new.user_id and w.deletion_detached)) then
    raise exception 'proton_price_snapshot_immutable' using errcode='22023';
  end if;
  return new;
end;
$$;

create function atum_private.account_deletion_legacy_ledger_guard() returns trigger
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  if tg_op='UPDATE' and pg_trigger_depth()>1 and new.user_id is distinct from old.user_id
    and (to_jsonb(new)-'user_id')=(to_jsonb(old)-'user_id')
    and exists(select 1 from atum_private.proton_wallets w join atum_private.proton_orders o
      using(user_id) where w.user_id=new.user_id and o.id=new.order_id
        and w.deletion_detached and o.deletion_detached) then
    return new;
  end if;
  raise exception 'action_evidence_is_append_only' using errcode='22023';
end $$;
create or replace trigger proton_ledger_append_only before update or delete on atum_private.proton_ledger
  for each row execute function atum_private.account_deletion_legacy_ledger_guard();

create function atum_private.account_deletion_commerce_finalize(p_request uuid,p_principal uuid,p_legacy uuid)
returns void language plpgsql set search_path=pg_catalog,pg_temp as $$
declare retained uuid:=gen_random_uuid(); orders integer:=0; wallets integer:=0;
begin
  if not atum_private.account_deletion_commerce_closeout_verified(
    p_request,p_principal,'commerce_closeout_verified') then
    raise exception 'account_deletion_commerce_d4_required' using errcode='PT409';
  end if;
  if p_legacy is not null then
    perform pg_advisory_xact_lock(hashtextextended('atum.proton-order:'||p_legacy::text,0));
    perform 1 from atum_private.proton_orders where user_id=p_legacy order by id for update;
    perform 1 from atum_private.proton_wallets where user_id=p_legacy for update;
    if cardinality(atum_private.account_deletion_commerce_unresolved(p_request))>0 then
      raise exception 'account_deletion_commerce_unresolved' using errcode='PT409';
    end if;
    update atum_private.proton_orders set user_id=retained,deletion_detached=true,checkout_url=null,
      payment_qr_code=null,payment_bank_bin=null,payment_account_number=null,
      payment_account_name=null,payment_description=null
      where user_id=p_legacy;
    get diagnostics orders=row_count;
    update atum_private.proton_wallets set user_id=retained,deletion_detached=true where user_id=p_legacy;
    get diagnostics wallets=row_count;
  end if;
  update atum_private.account_deletion_commerce_closeouts set finalized_at=clock_timestamp(),
    legacy_retention=jsonb_build_object('orders',orders,'wallets',wallets) where request=p_request;
end $$;

-- Extend the existing eraser only after the distinct legacy verifier and
-- approver have been checked. Missing legacy identity is a checked null.
do $legacy$
declare body text; marker text:=' if s.legacy_user is null then';
begin
  body:=pg_get_functiondef('atum_private.account_deletion_erase_legacy(uuid,uuid)'::regprocedure);
  if length(body)-length(replace(body,marker,''))<>length(marker) then
    raise exception '0587 S10 legacy predecessor drift';
  end if;
  execute replace(body,marker,' if atum_private.account_deletion_commerce_d4_decided(p_request) then
   perform atum_private.account_deletion_commerce_finalize(p_request,p_principal,s.legacy_user);
 end if;
'||marker);
  body:=pg_get_functiondef('atum.record_proton_payment(bigint,text,bigint,text,text)'::regprocedure);
  marker:='  -- Paid evidence wins';
  if length(body)-length(replace(body,marker,''))<>length(marker) then
    raise exception '0587 legacy payment predecessor drift';
  end if;
  execute replace(body,marker,'  if order_row.deletion_detached and target_status=''paid'' then
    raise exception ''legacy_detached_payment_requires_support'' using errcode=''PT409'';
  end if;
'||marker);
end $legacy$;

-- A reversal racing S10 takes the transaction row first in the existing
-- reconciler. A reversal arriving after finalization also respects the D4
-- receipt for older purchases without a token to tombstone.
do $apple$
declare body text; marker text:='if v_event_at<=t.reversal_event_at or exists';
begin
  body:=pg_get_functiondef('atum.apple_refund_transaction(text,text,uuid)'::regprocedure);
  if length(body)-length(replace(body,marker,''))<>length(marker) then
    raise exception '0587 Apple refund predecessor drift';
  end if;
  execute replace(body,marker,'if exists(select 1 from atum_private.account_deletion_commerce_closeouts c
      where c.principal=t.owner and c.finalized_at is not null)
      or v_event_at<=t.reversal_event_at or exists');
end $apple$;

-- With the closeout on, a request that has a D4 decision completes S6 only on
-- the closed receipt; the 0573 empty-account proof no longer applies to it.
-- With the closeout off this is false and S6 is exactly 0573.
create function atum_private.account_deletion_commerce_d4_decided(p_request uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce((select closeout_enabled from atum_private.account_deletion_commerce_settings where singleton),false)
    and exists(select 1 from atum_private.account_deletion_commerce_closeouts where request=p_request)
$$;

-- Two transitions in place of 0573's one: the receipt gate for a decided
-- request, then 0573's predicate verbatim for every other request.
do $step$
declare body text; marker text;
begin
  body:=pg_get_functiondef('atum_private.account_deletion_operator_step(uuid,text,text,text,text)'::regprocedure);
  marker:='if p_system=''commerce'' and v_to=''done'' and (p_note is distinct from ''commerce_empty_verified''';
  if length(body)-length(replace(body,marker,''))<>length(marker) then
    raise exception '0587 S6 transition predecessor drift';
  end if;
  body:=replace(body,marker,'if p_system=''commerce'' and v_to=''done''
    and atum_private.account_deletion_commerce_d4_decided(r.id)
    and not atum_private.account_deletion_commerce_closeout_verified(r.id,r.principal,p_note) then
    raise exception ''account_deletion_commerce_d4_required'' using errcode=''PT409'';
  end if;
  if p_system=''commerce'' and v_to=''done''
    and not atum_private.account_deletion_commerce_d4_decided(r.id)
    and (p_note is distinct from ''commerce_empty_verified''');
  marker:='-- TODO(D4): replace the empty-account proof with the commerce closeout receipt.';
  if length(body)-length(replace(body,marker,''))<>length(marker) then
    raise exception '0587 S6 transition comment drift';
  end if;
  execute replace(body,marker,'-- 0587: an undecided request keeps the 0573 empty-account proof.');
end $step$;

revoke all on function atum_private.account_deletion_refund_decision(uuid),
  atum_private.account_deletion_commerce_unresolved(uuid),
  atum_private.account_deletion_commerce_enabled(),
  atum_private.account_deletion_commerce_json(uuid),
  atum_private.account_deletion_operator_commerce_decide(uuid,text),
  atum_private.account_deletion_operator_commerce_refund(uuid,text,text,text,text),
  atum_private.account_deletion_operator_commerce_close(uuid,text,text),
  atum_private.account_deletion_commerce_closeout_verified(uuid,uuid,text),
  atum_private.account_deletion_commerce_d4_decided(uuid),
  atum_private.account_deletion_commerce_lock(uuid,boolean),
  atum_private.account_deletion_apple_basis(uuid),
  atum_private.account_deletion_payos_basis(uuid),
  atum_private.account_deletion_payos_alloc(uuid,bigint),
  atum_private.account_deletion_commerce_stale(atum_private.account_deletion_commerce_closeouts,jsonb),
  atum_private.account_deletion_commerce_has_decision(uuid),
  atum_private.account_deletion_payos_receipt(uuid,atum_private.account_deletion_commerce_refunds),
  atum_private.account_deletion_legacy_ledger_guard(),
  atum_private.account_deletion_legacy_wallet_child_guard(),
  atum_private.account_deletion_payos_shrunk(atum_private.account_deletion_commerce_closeouts),
  atum_private.account_deletion_commerce_finalize(uuid,uuid,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum_private.account_deletion_operator_commerce_decide(uuid,text),
  atum_private.account_deletion_operator_commerce_refund(uuid,text,text,text,text),
  atum_private.account_deletion_operator_commerce_close(uuid,text,text),
  atum_private.account_deletion_commerce_json(uuid)
  to account_deletion_operator;
commit;
