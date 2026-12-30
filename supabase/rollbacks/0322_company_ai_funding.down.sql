-- Remove the 0322 company-wallet checkout surface. Refuse once a company order
-- exists: dropping its payee discriminator would turn organization funds into a
-- personal-order shape and would destroy payment/refund recovery evidence.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if not exists (
      select 1 from information_schema.columns
      where table_schema='atum_private' and table_name='matrix_proton_topup_orders'
        and column_name='payee_kind'
    ) or to_regprocedure('atum.company_wallet_v2(uuid,uuid)') is null then
    raise exception '0322 rollback refused: migration is not fully applied';
  end if;
  if exists(select 1 from atum_private.matrix_proton_topup_orders where payee_kind='company') then
    raise exception '0322 rollback refused: company top-up orders exist';
  end if;
end $guard$;

drop function atum.company_proton_topup_record_payment(bigint,text,bigint,text,text);
drop function atum.company_proton_topup_record_payment_details(uuid,bigint,bigint,text,text,text,text,text);
drop function atum.company_proton_topup_record_creation_rejection(uuid,text);
drop function atum.company_proton_topup_claim_creation(uuid);
drop function atum.company_proton_topup_for_provider(bigint);
drop function atum.company_proton_topup_order(uuid,uuid,uuid);
drop function atum.company_proton_topup_create(uuid,uuid,jsonb,text);
drop function atum.company_proton_topup_owner_authorize(uuid,uuid);
drop function atum.company_proton_topup_catalog(uuid,uuid);
drop function atum.company_wallet_v2(uuid,uuid);
drop function atum_private.company_proton_topup_envelope(atum_private.matrix_proton_topup_orders);
drop function atum_private.company_proton_topup_adapter_order(atum_private.matrix_proton_topup_orders);
drop function atum_private.company_proton_topup_order_v2(atum_private.matrix_proton_topup_orders);
drop function atum_private.company_ai_enabled_for_wallet(uuid);
drop function atum_private.company_wallet_balances_v2(uuid);

-- Restore 0167's active-company credit authority exactly.
create or replace function atum.company_funding_credit(p_company uuid,p_amount bigint,p_reference text,p_request uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb;
begin
  if p_request is null then raise exception 'matrix_invalid'; end if;
  if p_amount is null or p_amount<=0 or p_reference is null or length(p_reference) not between 1 and 200
    then perform ledger._fail('ledger_invalid_argument'); end if;
  v_result := ledger._replay('topup','company-credit:'||p_request::text,
    ledger._fingerprint(jsonb_build_array('topup',p_company,p_amount,p_reference)));
  if v_result is not null then return v_result; end if;
  return ledger._topup(p_company,p_amount,p_reference,'company-credit:'||p_request::text,
    atum_private.company_ledger_accounts(p_company));
end $$;

-- Restore the pre-0322 payment recorder. 0190 is production-held, so this
-- restores 0190's refund-aware body where that migration is applied and the
-- earlier 0164 body (no refund marker) where it is not. The refund read is a
-- guarded dynamic statement because the relation may not exist at all.
create or replace function atum.matrix_proton_topup_record_payment(
  p_order_code bigint, p_provider_id text, p_amount_vnd bigint, p_status text, p_checkout_url text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_order atum_private.matrix_proton_topup_orders;
  v_marker jsonb := '{}'::jsonb;
  v_refunded boolean := false;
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
  if to_regclass('atum_private.matrix_proton_topup_refunds') is not null then
    execute 'select exists(select 1 from atum_private.matrix_proton_topup_refunds r
        where r.order_id=$1 and r.category=$2 and r.order_status<>$3)'
      into v_refunded using v_order.id, 'uncredited', 'paid';
    if v_refunded then v_marker := jsonb_build_object('refunded', true); end if;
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

revoke all on function atum.company_funding_credit(uuid,bigint,text,uuid),
  atum.matrix_proton_topup_record_payment(bigint,text,bigint,text,text)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
do $$
begin
  if exists (select 1 from pg_roles where rolname='ledger_operator') then
    execute format('revoke all on function
      atum.company_funding_credit(uuid,bigint,text,uuid),
      atum.matrix_proton_topup_record_payment(bigint,text,bigint,text,text)
      from %I','ledger_operator');
  end if;
end $$;
grant execute on function atum.company_funding_credit(uuid,bigint,text,uuid),
  atum.matrix_proton_topup_record_payment(bigint,text,bigint,text,text) to service_role;

drop function atum_private.company_funding_grant_promo(uuid,bigint,text,text);
drop function atum_private.company_ledger_accounts_for_credit(uuid);
drop trigger matrix_proton_topup_payee_guard on atum_private.matrix_proton_topup_orders;
drop function atum_private.matrix_proton_topup_payee_guard();
drop index atum_private.matrix_proton_topup_company_history;
alter table atum_private.matrix_proton_topup_orders
  drop constraint matrix_proton_topup_payee_shape,
  drop column purchased_by,
  drop column payee_principal,
  drop column payee_kind;

commit;
