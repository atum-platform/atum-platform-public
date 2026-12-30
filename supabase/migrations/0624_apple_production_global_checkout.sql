-- REQ-ASC-2519-REJECT-01 P-3 (owner, 2026-12-09): open Production Apple checkout
-- for every App Store storefront, with the same two packs Sandbox sells, so
-- production and Sandbox catalogues no longer flip (App Review 2.5.19).
-- Lifts the 0439/0570 pre-launch gate and the Vietnam-only credit check. Every
-- other purchase invariant (signed environment, bundle, appAccountToken binding,
-- consumable/quantity, product window, active human owner, idempotency, refund
-- fence, Sandbox allowlist and cap) is unchanged. No grant is widened.
begin;
set local lock_timeout='5s';
set local statement_timeout='60s';

-- Refuse an unexpected predecessor: 0570's d1 body (VNM check) or this file's own.
do $preflight$
declare body text;
begin
  select prosrc into body from pg_proc
    where oid=to_regprocedure('atum_private.apple_record_transaction_d1(text,uuid,jsonb,jsonb)');
  if body is null or (position($v$or p_transaction->>'storefront' is distinct from 'VNM'$v$ in body)=0
    and position($v$or coalesce(p_transaction->>'storefront','') !~ '^[A-Z]{3}$'$v$ in body)=0) then
    raise exception '0624 refused: unexpected apple_record_transaction_d1 predecessor';
  end if;
  if to_regclass('atum_private.apple_checkout_settings') is null or to_regclass('atum_private.apple_products') is null then
    raise exception '0624 refused: Apple checkout tables missing';
  end if;
end $preflight$;

-- 1. Drop the pre-launch CHECK (unnamed in 0439/0570) by its exact expression.
do $gate$
declare c record;
begin
  for c in select conname from pg_constraint
    where conrelid='atum_private.apple_checkout_settings'::regclass and contype='c'
      and pg_get_expr(conbin,conrelid)='((environment = ''sandbox''::text) OR (NOT apple_checkout_enabled))'
  loop
    execute format('alter table atum_private.apple_checkout_settings drop constraint %I',c.conname);
  end loop;
end $gate$;
insert into atum_private.apple_checkout_settings(environment,apple_checkout_enabled)
  values('sandbox',true),('production',true)
  on conflict(environment) do update set apple_checkout_enabled=true;
comment on column atum_private.apple_checkout_settings.apple_checkout_enabled is
  '0624 (REQ-ASC-2519-REJECT-01): Production and Sandbox checkout are both open. Closing an environment stops new appAccountToken issuance and checkoutOpen; in-flight purchases still settle.';

-- 2. Production sells exactly the Sandbox packs. Amounts and IDs are immutable
-- (apple_product_guard); a retired (disabled_at) ID is never re-enabled here.
insert into atum_private.apple_products(environment,product_id,pack_id,paid_micro_protons,bonus_micro_protons,enabled,catalog_version)
select 'production',s.product_id,s.pack_id,s.paid_micro_protons,s.bonus_micro_protons,false,s.catalog_version
from atum_private.apple_products s
where s.environment='sandbox' and s.product_id in ('com.atum.mobile.protons.100k','com.atum.mobile.protons.500k')
on conflict(environment,product_id) do nothing;
do $products$
begin
  if (select count(*) from atum_private.apple_products p
      join atum_private.apple_products s on s.environment='sandbox' and s.product_id=p.product_id
      where p.environment='production' and p.disabled_at is null
        and (p.product_id,p.pack_id,p.paid_micro_protons,p.bonus_micro_protons) in (
          ('com.atum.mobile.protons.100k','pack_100k',95000000000::bigint,5000000000::bigint),
          ('com.atum.mobile.protons.500k','pack_500k',395000000000::bigint,105000000000::bigint))
        and (s.pack_id,s.paid_micro_protons,s.bonus_micro_protons)=(p.pack_id,p.paid_micro_protons,p.bonus_micro_protons))<>2 then
    raise exception '0624 refused: production packs are missing, retired, or differ from Sandbox';
  end if;
end $products$;
update atum_private.apple_products set enabled=true
  where environment='production' and product_id in ('com.atum.mobile.protons.100k','com.atum.mobile.protons.500k') and not enabled;

-- 3. Production credit accepts any well-formed App Store storefront (ISO 3166-1
-- alpha-3). Null or malformed storefront stays a durable needs_support outcome.
-- Body is 0570's verbatim except that single storefront line.
create or replace function atum_private.apple_record_transaction_d1(p_environment text,p_caller uuid,p_transaction jsonb,p_notification jsonb default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  tx text:=p_transaction->>'transactionId'; t atum_private.apple_transactions;
  token atum_private.apple_account_tokens; product atum_private.apple_products;
  owner_id uuid; token_id uuid; purchased timestamptz; paid jsonb; bonus jsonb;
  was_credited boolean:=false; response_state text; n uuid; refund_only boolean:=false;
  a ledger.principal_accounts;
begin
  if p_environment not in ('sandbox','production') or p_environment is null then raise exception 'apple_invalid'; end if;
  if p_notification is not null then
    n:=(p_notification->>'notificationUUID')::uuid;
    insert into atum_private.apple_notifications(notification_uuid,environment,notification_type,transaction_id,signed_date,evidence)
      values(n,p_environment,p_notification->>'notificationType',tx,
        to_timestamp((p_notification->>'signedDate')::numeric/1000),
        (p_notification-'notificationUUID') || jsonb_build_object('transaction',p_transaction-'appAccountToken'))
      on conflict(notification_uuid) do nothing;
    if not found then return jsonb_build_object('recorded',true); end if;
    if p_notification->>'notificationType'='REFUND' then
      refund_only:=true; -- Never claw back in P1, but block an out-of-order first credit.
    elsif p_notification->>'notificationType'<>'ONE_TIME_CHARGE' then
      return jsonb_build_object('recorded',true);
    end if;
  end if;
  if tx is null or tx !~ '^[0-9]{1,32}$' then raise exception 'apple_invalid'; end if;
  if p_transaction->>'environment' is distinct from (case p_environment when 'sandbox' then 'Sandbox' else 'Production' end)
    then raise exception 'apple_environment_mismatch'; end if;
  -- Malformed or absent binding is a durable support outcome for a real payment.
  if coalesce(p_transaction->>'appAccountToken','') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' then
    token_id:=(p_transaction->>'appAccountToken')::uuid;
    select owner into owner_id from atum_private.apple_account_tokens where environment=p_environment and app_account_token=token_id;
    if owner_id is not null then perform 1 from atum.principals where id=owner_id for share; end if;
    select * into token from atum_private.apple_account_tokens where environment=p_environment and app_account_token=token_id for share;
    owner_id:=token.owner;
  end if;
  insert into atum_private.apple_transactions(environment,transaction_id) values(p_environment,tx) on conflict do nothing;
  select * into t from atum_private.apple_transactions where environment=p_environment and transaction_id=tx for update;
  was_credited:=t.state='credited';
  -- A purchase delivered while revoked can supply a binding absent from the
  -- refund notice. Use the principal and token already locked above.
  if t.state='revoked' and t.owner is null and t.app_account_token is null
    and t.paid_operation is null and t.sandbox_operation is null and owner_id is not null
    and token.tombstoned_at is null
    and exists(select 1 from atum.principals where id=owner_id and kind='human' and state='active') then
    update atum_private.apple_transactions set owner=owner_id,app_account_token=token_id
      where environment=p_environment and transaction_id=tx;
  end if;
  if refund_only and t.state='needs_support' then
    update atum_private.apple_transactions set state='revoked',updated_at=clock_timestamp(),
      revocation_date=coalesce(to_timestamp((p_transaction->>'revocationDate')::numeric/1000),clock_timestamp())
      where environment=p_environment and transaction_id=tx;
    return jsonb_build_object('recorded',true);
  end if;
  if t.state='received' then
    if t.owner is not null and (t.owner,t.app_account_token) is distinct from (owner_id,token_id) then
      raise exception 'apple_invalid';
    end if;
    purchased:=to_timestamp((p_transaction->>'purchaseDate')::numeric/1000);
    select * into product from atum_private.apple_products where environment=p_environment and product_id=p_transaction->>'productId';
    update atum_private.apple_transactions set original_transaction_id=p_transaction->>'originalTransactionId',
      product_id=p_transaction->>'productId',app_account_token=token_id,owner=owner_id,purchase_date=purchased,
      revocation_date=case when refund_only then coalesce(to_timestamp((p_transaction->>'revocationDate')::numeric/1000),clock_timestamp())
        else to_timestamp((p_transaction->>'revocationDate')::numeric/1000) end,
      verified_facts=p_transaction-'appAccountToken'
      where environment=p_environment and transaction_id=tx;
    if token.tombstoned_at is not null then t.state:='orphaned';
    elsif refund_only or p_transaction->>'revocationDate' is not null then t.state:='revoked';
    elsif p_transaction->>'type' is distinct from 'Consumable' or p_transaction->>'quantity' is distinct from '1'
      or product.product_id is null or purchased is null or purchased<product.enabled_from
      or (not product.enabled and (product.disabled_at is null or purchased>=product.disabled_at))
      or owner_id is null or not exists(select 1 from atum.principals where id=owner_id and kind='human' and state='active')
      or coalesce(p_transaction->>'storefront','') !~ '^[A-Z]{3}$'
      then t.state:='needs_support';
    else
      -- Take the union of both legs' locks before either write to avoid mixed-bucket deadlocks.
      a:=ledger._accounts(owner_id);
      perform ledger._lock(array[a.paid,a.promo,ledger._system('topup_apple'),ledger._system('promo')]);
      paid:=ledger.topup_apple(owner_id,product.paid_micro_protons,'apple-'||p_environment||':'||tx,'apple:'||p_environment||':'||tx||':paid');
      if product.bonus_micro_protons>0 then bonus:=ledger.grant_promo(owner_id,product.bonus_micro_protons,
        'apple-'||p_environment||':'||tx,'apple:'||p_environment||':'||tx||':bonus'); end if;
      update atum_private.apple_transactions set paid_micro_protons=product.paid_micro_protons,
        bonus_micro_protons=product.bonus_micro_protons,paid_operation=(paid->>'operation')::uuid,
        bonus_operation=(bonus->>'operation')::uuid where environment=p_environment and transaction_id=tx;
      t.state:='credited';
    end if;
    update atum_private.apple_transactions set state=t.state,updated_at=clock_timestamp(),
      support_reason=case when t.state='needs_support' then 'purchase_check_failed' else null end
      where environment=p_environment and transaction_id=tx;
  end if;
  if refund_only then return jsonb_build_object('recorded',true); end if;
  select * into t from atum_private.apple_transactions where environment=p_environment and transaction_id=tx;
  response_state:=case when t.state='orphaned' then 'needs_support'
    when t.state='credited' and t.owner is distinct from p_caller then 'credited_to_other_account'
    when t.state='credited' and was_credited then 'already_credited' else t.state end;
  return jsonb_build_object('transactionId',tx,'state',response_state,'finish',true,
    'credited',case when response_state='credited' then jsonb_build_object('paidMicroProtons',t.paid_micro_protons,
      'bonusMicroProtons',t.bonus_micro_protons) else null end,
    'balances',case when response_state='credited' then ledger._balances(t.owner) else null end);
end $$;
revoke all on function atum_private.apple_record_transaction_d1(text,uuid,jsonb,jsonb)
  from public,anon,authenticated,service_role,ledger_service;

do $verify$
begin
  if exists(select 1 from pg_constraint where conrelid='atum_private.apple_checkout_settings'::regclass and contype='c'
      and pg_get_expr(conbin,conrelid)='((environment = ''sandbox''::text) OR (NOT apple_checkout_enabled))')
    or (select count(*) from atum_private.apple_checkout_settings where apple_checkout_enabled)<>2
    or (select count(*) from atum_private.apple_products where environment='production' and enabled
      and product_id in ('com.atum.mobile.protons.100k','com.atum.mobile.protons.500k'))<>2
    or position($v$is distinct from 'VNM'$v$ in (select prosrc from pg_proc
      where oid='atum_private.apple_record_transaction_d1(text,uuid,jsonb,jsonb)'::regprocedure))>0 then
    raise exception '0624 verification failed';
  end if;
end $verify$;
commit;
