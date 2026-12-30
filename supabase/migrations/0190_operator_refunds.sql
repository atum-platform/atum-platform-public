-- Operator refund path for launch (ST11): Proton claw-back for PayOS top-up
-- refunds, an append-only refund record per top-up, a read-only support lookup and
-- a dedicated ledger_operator role. Store purchase refunds keep using the existing
-- ledger.reverse through the Marketplace operator command; this migration only
-- gives that command a credential that can call it.
--
-- Terms of Service section 8 (effective 2026-10-07) decide what is refundable:
--   * failed or duplicate payments: the full VND amount at the buyer's choice
--     (category 'uncredited': no Proton moves, the operator records the VND);
--   * within 14 days of a top-up: the unused purchased Protons of that top-up at
--     1 VND per Proton, the top-up's bonus removed and any used bonus deducted
--     (category 'unused');
--   * section 12 closure or end of service: unused purchased Protons with no window
--     (category 'closure').
-- The VND transfer itself is manual: the operator pays from the bank and records
-- its reference. Protons leave the account first, so they cannot be spent while
-- the transfer is pending.
--
-- A failed payment is refunded only once PayOS has settled the order (cancelled or
-- expired), and atum.matrix_proton_topup_record_payment is redefined so that a later
-- 'paid' for such an order records the status without crediting Protons: the person
-- never gets both the VND and the Protons for one payment.
--
-- Every uncredited refund names the incoming bank transfer it returns (its bank
-- reference, normalised to upper case without spaces or the separators - . _ : / #,
-- so FT123, ft-123 and FT.123 are one transfer); one incoming transfer is refunded once,
-- with or without an order code. An order-linked one must match the order's amount
-- unless the operator names the wrong amount explicitly. One outgoing bank transfer
-- (the refund's payment) is recorded against one refund only.

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'ledger_operator') then
    -- NOLOGIN like ledger_service: an operator enables login with a password per
    -- environment only when refunds or support lookups are needed.
    create role ledger_operator nologin;
  end if;
end $$;

-- ── Ledger: claw_back ───────────────────────────────────────────────────────────────
-- A partial, once-only return of a top-up or promo credit to its system source.
-- ledger.reverse is all or nothing, which a top-up whose Protons are partly spent
-- can never satisfy; claw_back moves at most the original credit and never below
-- zero (principal accounts refuse negative balances).
alter table ledger.operations drop constraint if exists operations_kind_check;
alter table ledger.operations add constraint operations_kind_check check (kind in
  ('topup', 'grant_promo', 'hold', 'settle_usage', 'settle_purchase', 'release', 'reverse',
   'cloud_trial_grant', 'cloud_admission_settle', 'claw_back'));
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

-- ledger.reverse, unchanged from 0143 except that it also refuses an operation that
-- was clawed back: a claw-back plus a full reversal would return more than the credit.
create or replace function ledger.reverse(p_operation uuid, p_reason text, p_actor text, p_key text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  fp text := ledger._fingerprint(jsonb_build_array('reverse', p_operation, p_reason, p_actor));
  op uuid := gen_random_uuid();
  o ledger.operations;
  requests ledger.transfer_request[];
  touched text[];
  total bigint;
  r jsonb;
begin
  if p_operation is null or p_reason is null or length(p_reason) not between 1 and 500
    or p_actor is null or length(p_actor) not between 1 and 200 then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  r := ledger._replay('reverse', p_key, fp);
  if r is not null then return r; end if;
  perform pg_advisory_xact_lock(hashtextextended('ledger.reverse:' || p_operation::text, 0));
  select * into o from ledger.operations where id = p_operation;
  if not found or o.kind not in ('topup', 'grant_promo', 'settle_usage', 'settle_purchase')
    or exists (select 1 from ledger.operations where kind in ('reverse', 'claw_back')
               and reference = p_operation::text) then
    perform ledger._fail('ledger_not_reversible');
  end if;
  -- Invert each original transfer. Money that left a holding bucket returns to
  -- the same principal's available bucket; a return-to-self is skipped.
  with original as (
    select t.from_account_id, t.to_account_id, t.amount::bigint as amount
    from ledger.pgledger_transfers t where t.metadata ->> 'operation' = p_operation::text
  ), mapped as (
    select o2.to_account_id as src,
      coalesce(
        (select case o2.from_account_id when pa.held_paid then pa.paid when pa.held_earned then pa.earned
                  when pa.held_promo then pa.promo end
         from ledger.principal_accounts pa
         where o2.from_account_id in (pa.held_paid, pa.held_earned, pa.held_promo)),
        o2.from_account_id) as dst,
      o2.amount
    from original o2
  )
  select coalesce(array_agg(row(src, dst, amount::numeric)::ledger.transfer_request) filter (where src <> dst), '{}'),
         coalesce(array_agg(src) || array_agg(dst), '{}'),
         coalesce(sum(amount) filter (where src <> dst), 0)
    into requests, touched, total
  from mapped;
  perform ledger._lock(touched);
  perform ledger._move(op, 'reverse', p_operation::text, requests);
  r := jsonb_build_object('operation', op, 'kind', 'reverse', 'reversed_operation', p_operation,
    'reversed_kind', o.kind, 'principal', o.principal, 'amount', total, 'reason', p_reason, 'actor', p_actor,
    'balances', ledger._balances(o.principal));
  return ledger._record(op, 'reverse', p_key, fp, o.principal, p_operation::text, r);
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

-- ── The person's view of a top-up, refund-aware ────────────────────────────────────
-- 0164's projection plus the refund state, so no app presents a refunded order as a
-- credited payment:
--   * 'credited': whether this order's payment credited Protons;
--   * 'refund': the refund of this order's own payment (unused, closure, or a failed
--     payment refunded in VND), or null. A refunded duplicate transfer of a paid order
--     is not a refund of the order and does not appear here.
-- An order refunded as a failed payment keeps the status it had when it was refunded
-- (cancelled or expired) in this view, even after a late PayOS 'paid' records 'paid' in
-- the table: shipped apps know only the status, and 'paid' there reads as "Protons
-- added". The table, record_payment's internals and the operator lookup keep the truth.
-- Same signature and attributes as 0164, so its callers and grants are unchanged.
create or replace function atum_private.matrix_proton_topup_order_json(v atum_private.matrix_proton_topup_orders)
returns jsonb language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  with refund as (
    select r.category, r.state, r.amount_vnd, r.order_status, r.created_at, r.transferred_at,
      (r.category = 'uncredited') as failed_payment
    from atum_private.matrix_proton_topup_refunds r
    where r.order_id = v.id and (r.category <> 'uncredited' or r.order_status <> 'paid')
    order by r.created_at limit 1
  )
  select jsonb_build_object(
    'id', v.id, 'package_id', v.pack_id, 'amount_vnd', v.amount_vnd,
    'paid_protons', v.paid_micro_protons, 'bonus_protons', v.bonus_micro_protons,
    'total_protons', v.paid_micro_protons + v.bonus_micro_protons, 'order_code', v.order_code,
    'status', case when f.failed_payment then
        case when f.order_status in ('cancelled', 'expired') then f.order_status else 'cancelled' end
      else v.status end,
    'checkout_url', v.checkout_url, 'created_at', v.created_at,
    'paid_at', case when f.failed_payment then null else v.paid_at end,
    'payment', case when v.status = 'pending' and f.failed_payment is null
        and v.payment_qr_code is not null and v.creation_expires_at is not null
      then jsonb_build_object('qr_code', v.payment_qr_code, 'bank_bin', v.payment_bank_bin,
        'account_number', v.payment_account_number, 'account_name', v.payment_account_name,
        'description', v.payment_description, 'expires_at', v.creation_expires_at)
      else null end,
    'credited', v.status = 'paid' and f.failed_payment is not true,
    'refund', case when f.category is not null then jsonb_build_object('category', f.category, 'state', f.state,
        'amount_vnd', f.amount_vnd, 'created_at', f.created_at, 'transferred_at', f.transferred_at) end)
  from (select 1) one left join refund f on true;
$$;

-- ── PayOS payment recording, refund-aware ──────────────────────────────────────────
-- 0164's function unchanged, except: when an order's payment was already refunded as
-- a failed payment (an uncredited refund recorded while the order was not paid), a
-- later verified 'paid' records the status but credits no Protons, and the result
-- carries "refunded": true. It never raises for this case: an error would make PayOS
-- retry the webhook forever. Serialized with operator_topup_refund by the order row
-- lock both take.
create or replace function atum.matrix_proton_topup_record_payment(
  p_order_code bigint, p_provider_id text, p_amount_vnd bigint, p_status text, p_checkout_url text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_order atum_private.matrix_proton_topup_orders;
  v_marker jsonb := '{}'::jsonb;
begin
  if p_provider_id is null or p_provider_id !~ '^[A-Za-z0-9_-]{1,128}$'
    or p_status not in ('pending', 'paid', 'cancelled', 'expired')
    or (p_checkout_url is not null and p_checkout_url <> 'https://pay.payos.vn/web/' || p_provider_id) then
    raise exception 'matrix_payment_mismatch';
  end if;
  select * into v_order from atum_private.matrix_proton_topup_orders where order_code = p_order_code for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if p_amount_vnd is null or v_order.amount_vnd <> p_amount_vnd
    or (v_order.provider_id is not null and v_order.provider_id <> p_provider_id) then
    raise exception 'matrix_payment_mismatch';
  end if;
  if exists (select 1 from atum_private.matrix_proton_topup_refunds r
             where r.order_id = v_order.id and r.category = 'uncredited' and r.order_status <> 'paid') then
    v_marker := jsonb_build_object('refunded', true);
  end if;
  if v_order.status = 'paid' then return atum_private.matrix_proton_topup_order_json(v_order) || v_marker; end if;
  -- A verified paid status is authoritative even when a prior non-paid read arrived first.
  if p_status = 'paid' then
    -- Already refunded in VND as a failed payment: record the truth, credit nothing.
    if v_marker = '{}'::jsonb then
      perform ledger.topup(v_order.owner, v_order.paid_micro_protons, 'matrix-payos:' || v_order.order_code::text,
        'matrix-payos:paid:' || v_order.id::text);
      perform ledger.grant_promo(v_order.owner, v_order.bonus_micro_protons, 'matrix-payos:' || v_order.order_code::text,
        'matrix-payos:promo:' || v_order.id::text);
    end if;
  elsif v_order.status in ('cancelled', 'expired') then
    return atum_private.matrix_proton_topup_order_json(v_order) || v_marker;
  end if;
  update atum_private.matrix_proton_topup_orders set status = p_status, provider_id = p_provider_id,
    checkout_url = coalesce(p_checkout_url, checkout_url), paid_at = case when p_status = 'paid' then clock_timestamp() else null end
    where id = v_order.id returning * into v_order;
  return atum_private.matrix_proton_topup_order_json(v_order) || v_marker;
end $$;

-- ── Refunds needing attention (read-only) ───────────────────────────────────────────
-- The Terms promise payment within 10 working days: refunds still awaiting their bank
-- transfer after p_days (default 7), oldest first, and orders PayOS confirmed paid after
-- they were refunded as failed (no Protons were credited; support should know).
create function atum.operator_refunds_due(p_days integer) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare d integer := coalesce(p_days, 7);
begin
  if d not between 0 and 365 then raise exception 'lookup_invalid' using errcode = 'P0001'; end if;
  return jsonb_build_object(
    'older_than_days', d,
    'awaiting_transfer', coalesce((select jsonb_agg(atum_private.matrix_proton_topup_refund_json(r)
        || jsonb_build_object('age_days', round((extract(epoch from clock_timestamp() - r.created_at) / 86400)::numeric, 1))
        order by r.created_at)
      from atum_private.matrix_proton_topup_refunds r
      where r.state = 'awaiting_transfer' and r.created_at < clock_timestamp() - make_interval(days => d)), '[]'::jsonb),
    'paid_after_failed_refund', coalesce((select jsonb_agg(jsonb_build_object(
        'order_code', o.order_code, 'owner', o.owner, 'paid_at', o.paid_at, 'refund_request_id', r.request_id,
        'refund_state', r.state) order by o.paid_at)
      from atum_private.matrix_proton_topup_refunds r
      join atum_private.matrix_proton_topup_orders o on o.id = r.order_id
      where r.category = 'uncredited' and r.order_status <> 'paid' and o.status = 'paid'), '[]'::jsonb));
end $$;

-- ── Support lookup (read-only) ──────────────────────────────────────────────────────
-- Finds a person by @handle, Matrix ID, principal ID, top-up order ID or order code and
-- returns their top-ups, refunds, balances and recent ledger entries. It returns no
-- e-mail, no payment QR/account details and no provider checkout link.
create function atum.operator_support_lookup(p_query text) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  q text := btrim(coalesce(p_query, ''));
  v_principal atum.principals;
  v_handle text;
  v_matched text;
  v_owner uuid;
begin
  if length(q) not between 1 and 300 or q ~ '[[:cntrl:][:space:]]' then
    raise exception 'lookup_invalid' using errcode = 'P0001';
  end if;
  if q ~ '^[0-9]{1,18}$' then
    select owner into v_owner from atum_private.matrix_proton_topup_orders where order_code = q::bigint;
    v_matched := 'order_code';
  elsif q ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    select id into v_owner from atum.principals where id = q::uuid;
    v_matched := 'principal';
    if v_owner is null then
      select owner into v_owner from atum_private.matrix_proton_topup_orders where id = q::uuid;
      v_matched := 'order_id';
    end if;
  elsif q ~ ':' then
    select principal into v_owner from atum_private.human_matrix_users
      where matrix_user = '@' || lower(regexp_replace(q, '^@', ''));
    v_matched := 'matrix_user';
  else
    select principal into v_owner from atum_private.aliases
      where handle = atum_private.alias_normalize(q) and state = 'assigned';
    v_matched := 'handle';
    if v_owner is null then
      -- A handle that is not in the alias directory: the localpart of a recorded Matrix ID.
      select min(principal::text)::uuid into v_owner from atum_private.human_matrix_users
        where split_part(matrix_user, ':', 1) = '@' || lower(regexp_replace(q, '^@', ''))
        having count(*) = 1;
      v_matched := 'matrix_localpart';
    end if;
  end if;
  if v_owner is null then
    return jsonb_build_object('found', false, 'query', q);
  end if;
  select * into v_principal from atum.principals where id = v_owner;
  select handle into v_handle from atum_private.aliases where principal = v_owner and state = 'assigned';
  return jsonb_build_object(
    'found', true, 'query', q, 'matched', v_matched,
    'refunds_overdue_everyone', (select count(*) from atum_private.matrix_proton_topup_refunds
      where state = 'awaiting_transfer' and created_at < clock_timestamp() - interval '7 days'),
    'principal', jsonb_build_object('id', v_principal.id, 'kind', v_principal.kind, 'state', v_principal.state,
      'created_at', v_principal.created_at, 'handle', v_handle,
      'matrix_user', (select m.matrix_user from atum_private.human_matrix_users m where m.principal = v_owner)),
    'balances', case when v_principal.kind = 'human' then ledger._balances(v_owner) end,
    'topups', coalesce((select jsonb_agg(jsonb_build_object(
        'order_code', o.order_code, 'id', o.id, 'pack', o.pack_id, 'amount_vnd', o.amount_vnd,
        'paid_micro_protons', o.paid_micro_protons, 'bonus_micro_protons', o.bonus_micro_protons,
        'status', o.status, 'created_at', o.created_at, 'paid_at', o.paid_at,
        'age_days', case when o.paid_at is not null
          then round((extract(epoch from clock_timestamp() - o.paid_at) / 86400)::numeric, 1) end)
        order by o.created_at desc)
      from (select * from atum_private.matrix_proton_topup_orders where owner = v_owner
            order by created_at desc limit 50) o), '[]'::jsonb),
    'refunds', coalesce((select jsonb_agg(atum_private.matrix_proton_topup_refund_json(r) order by r.created_at desc)
      from atum_private.matrix_proton_topup_refunds r where r.owner = v_owner), '[]'::jsonb),
    'recent_ledger', case when v_principal.kind = 'human' then coalesce((select jsonb_agg(jsonb_build_object(
        'at', s.at, 'kind', s.kind, 'bucket', s.bucket, 'amount', s.amount, 'reference', s.reference))
      from ledger.statement(v_owner, 30, null) s), '[]'::jsonb) end);
end $$;

-- ── Privileges ─────────────────────────────────────────────────────────────────────
revoke all on function ledger.claw_back(uuid, bigint, text, text, text) from public;
do $$
declare api_role text;
begin
  foreach api_role in array array['anon', 'authenticated', 'service_role', 'ledger_service', 'ledger_monitor'] loop
    if exists (select 1 from pg_roles where rolname = api_role) then
      execute format('revoke all on function ledger.claw_back(uuid, bigint, text, text, text) from %I', api_role);
    end if;
  end loop;
end $$;
revoke all on function atum_private.matrix_proton_topup_refund_guard(),
  atum_private.matrix_proton_topup_refund_json(atum_private.matrix_proton_topup_refunds),
  atum.operator_topup_refund(bigint, text, text, text, bigint, text, boolean, bigint),
  atum.operator_topup_refund_transferred(text, text, text),
  atum.operator_support_lookup(text),
  atum.operator_refunds_due(integer)
  from public, anon, authenticated, service_role;

-- ledger_operator: the operator's refund and support credential. It can reverse a
-- ledger operation (Store purchase refunds), read balances and statements, run the
-- top-up refund and support lookup functions, and nothing else: no table access,
-- no topup, no grant_promo, no direct claw_back, no hold.
grant usage on schema atum, ledger to ledger_operator;
grant execute on function
  ledger.reverse(uuid, text, text, text),
  ledger.balances(uuid),
  ledger.statement(uuid, integer, timestamptz),
  ledger.check_invariants(),
  atum.operator_topup_refund(bigint, text, text, text, bigint, text, boolean, bigint),
  atum.operator_topup_refund_transferred(text, text, text),
  atum.operator_support_lookup(text),
  atum.operator_refunds_due(integer)
to ledger_operator;
