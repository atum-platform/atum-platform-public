-- Rollback of 0190_operator_refunds.sql.  Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0190_operator_refunds.down.sql
--
-- To stop refunds without a schema change, use `alter role atum_support_operator nologin;`
-- instead. This file removes the refund path itself and is refused once any refund has
-- moved money or been recorded: a claw_back operation cannot be represented after the
-- kind constraint narrows, and the refund records are evidence of VND owed or paid.
-- Those cases need a reviewed forward fix, never this file.
--
-- It restores 0143's ledger.reverse, 0164's atum.matrix_proton_topup_record_payment and
-- atum_private.matrix_proton_topup_order_json, and 0158's operations_kind_check verbatim, and drops the claw-back, the refund records,
-- the operator functions and the ledger_operator role. The refund records' indexes,
-- including the one-refund-per-transfer unique indexes on the incoming reference
-- (normalised) and the outgoing bank reference, go with the table; the explicit drops
-- below fail loudly if this file meets a schema it was not written for. A login that is
-- a member of ledger_operator (atum_support_operator) is not dropped here: drop it, or
-- set it nologin, by hand first, and delete its DSN from custody.
begin;

-- Lock before checking: a refund or claw-back committed between the check and the drop
-- would otherwise be dropped silently. Writers wait (briefly) until this commits.
lock table atum_private.matrix_proton_topup_refunds, ledger.operations in exclusive mode;

do $$
begin
  if exists (select 1 from ledger.operations where kind = 'claw_back') then
    raise exception 'rollback_refused: claw_back operations exist; forward-fix instead';
  end if;
  if exists (select 1 from atum_private.matrix_proton_topup_refunds) then
    raise exception 'rollback_refused: top-up refund records exist; forward-fix instead';
  end if;
end $$;

-- 0164's order projection (no refund state).
create or replace function atum_private.matrix_proton_topup_order_json(v atum_private.matrix_proton_topup_orders)
returns jsonb language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object(
    'id', v.id, 'package_id', v.pack_id, 'amount_vnd', v.amount_vnd,
    'paid_protons', v.paid_micro_protons, 'bonus_protons', v.bonus_micro_protons,
    'total_protons', v.paid_micro_protons + v.bonus_micro_protons, 'order_code', v.order_code,
    'status', v.status, 'checkout_url', v.checkout_url, 'created_at', v.created_at, 'paid_at', v.paid_at,
    'payment', case when v.status = 'pending' and v.payment_qr_code is not null and v.creation_expires_at is not null
      then jsonb_build_object('qr_code', v.payment_qr_code, 'bank_bin', v.payment_bank_bin,
        'account_number', v.payment_account_number, 'account_name', v.payment_account_name,
        'description', v.payment_description, 'expires_at', v.creation_expires_at)
      else null end);
$$;

-- 0164's payment recorder: a verified paid always credits.
create or replace function atum.matrix_proton_topup_record_payment(
  p_order_code bigint, p_provider_id text, p_amount_vnd bigint, p_status text, p_checkout_url text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_order atum_private.matrix_proton_topup_orders;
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
  if v_order.status = 'paid' then return atum_private.matrix_proton_topup_order_json(v_order); end if;
  -- A verified paid status is authoritative even when a prior non-paid read arrived first.
  if p_status = 'paid' then
    perform ledger.topup(v_order.owner, v_order.paid_micro_protons, 'matrix-payos:' || v_order.order_code::text,
      'matrix-payos:paid:' || v_order.id::text);
    perform ledger.grant_promo(v_order.owner, v_order.bonus_micro_protons, 'matrix-payos:' || v_order.order_code::text,
      'matrix-payos:promo:' || v_order.id::text);
  elsif v_order.status in ('cancelled', 'expired') then
    return atum_private.matrix_proton_topup_order_json(v_order);
  end if;
  update atum_private.matrix_proton_topup_orders set status = p_status, provider_id = p_provider_id,
    checkout_url = coalesce(p_checkout_url, checkout_url), paid_at = case when p_status = 'paid' then clock_timestamp() else null end
    where id = v_order.id returning * into v_order;
  return atum_private.matrix_proton_topup_order_json(v_order);
end $$;

-- 0143's ledger.reverse (refuses only an operation that was already reversed).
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
    or exists (select 1 from ledger.operations where kind = 'reverse' and reference = p_operation::text) then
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

drop function atum.operator_support_lookup(text);
drop function atum.operator_refunds_due(integer);
drop function atum.operator_topup_refund_transferred(text, text, text);
drop function atum.operator_topup_refund(bigint, text, text, text, bigint, text, boolean, bigint);
drop function atum_private.matrix_proton_topup_refund_json(atum_private.matrix_proton_topup_refunds);
drop index atum_private.matrix_proton_topup_refunds_incoming_once;
drop index atum_private.matrix_proton_topup_refunds_bank_reference_once;
drop table atum_private.matrix_proton_topup_refunds;
drop function atum_private.matrix_proton_topup_refund_guard();
drop function ledger.claw_back(uuid, bigint, text, text, text);

-- 0158's kind constraint.
drop index ledger.operations_clawed_back_once;
alter table ledger.operations drop constraint if exists operations_kind_check;
alter table ledger.operations add constraint operations_kind_check check (kind in
  ('topup', 'grant_promo', 'hold', 'settle_usage', 'settle_purchase', 'release', 'reverse',
   'cloud_trial_grant', 'cloud_admission_settle'));

-- ledger_operator owns nothing; remove its grants, then the role.
revoke execute on function
  ledger.reverse(uuid, text, text, text),
  ledger.balances(uuid),
  ledger.statement(uuid, integer, timestamptz),
  ledger.check_invariants()
from ledger_operator;
revoke usage on schema atum, ledger from ledger_operator;
drop role ledger_operator;

commit;
