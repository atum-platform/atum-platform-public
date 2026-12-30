-- IAP-2b: keep reconciliation claims Sandbox-only and report credits from settlement.
begin;
set local lock_timeout='5s';
set local statement_timeout='60s';

do $$ begin
  if to_regprocedure('atum.apple_reconciliation_candidates(integer)') is null
    or to_regprocedure('atum_private.apple_record_sandbox_transaction(text,uuid,jsonb,jsonb)') is null then
    raise exception '0581 requires the 0570/0576 Apple reconciliation functions';
  end if;
end $$;

-- Change only the repeat-claim interval. Preserve the settle window, claim order,
-- SKIP LOCKED semantics and existing service-role grant from 0576.
-- Shell passes a limit of one immediately before each Apple lookup.
create or replace function atum.apple_reconciliation_candidates(p_limit integer)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb; stamp timestamptz:=clock_timestamp();
begin
  if p_limit is null or p_limit not between 1 and 500 then raise exception 'apple_invalid'; end if;
  with claimed as (
    select t.environment,t.transaction_id,t.reconciliation_checked_at,t.updated_at
    from atum_private.apple_transactions t
    where t.environment='sandbox'
      and (t.state in ('received','needs_support') or t.support_reason='refund_reconciliation_required')
      and t.updated_at<stamp-interval '10 minutes'
      and (t.reconciliation_checked_at is null or t.reconciliation_checked_at<stamp -
        case when t.state='needs_support' then interval '24 hours' else interval '10 minutes' end)
    order by t.reconciliation_checked_at nulls first,t.updated_at,t.transaction_id
    limit p_limit for update skip locked
  ), stamped as (
    -- One stamp per claim keeps the rotation order deterministic (ties fall back to updated_at).
    update atum_private.apple_transactions t set reconciliation_checked_at=stamp
    from claimed c where t.environment=c.environment and t.transaction_id=c.transaction_id
    returning t.environment,t.transaction_id,t.state,c.reconciliation_checked_at,c.updated_at
  )
  select coalesce(jsonb_agg(jsonb_build_object('environment',s.environment,'transactionId',s.transaction_id,
      'state',s.state) order by s.reconciliation_checked_at nulls first,s.updated_at,s.transaction_id),'[]'::jsonb)
    into r from stamped s;
  return r;
end $$;

-- Refresh the 0570 Sandbox purchase function. Report creditApplied only for
-- callerless settlement without a notification, using the state read under lock.
create or replace function atum_private.apple_record_sandbox_transaction(p_environment text,p_caller uuid,p_transaction jsonb,p_notification jsonb default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  tx text:=p_transaction->>'transactionId'; t atum_private.apple_transactions;
  token atum_private.apple_account_tokens; product atum_private.apple_products;
  owner_id uuid; token_id uuid; purchased timestamptz; paid jsonb;
  was_credited boolean:=false; response_state text; n uuid; refund_only boolean:=false;
  quota atum_private.apple_sandbox_allowlist; used bigint;
begin
  if p_environment is distinct from 'sandbox' then raise exception 'apple_invalid'; end if;
  token_id:=case when coalesce(p_transaction->>'appAccountToken','') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
    then (p_transaction->>'appAccountToken')::uuid else null end;
  select owner into owner_id from atum_private.apple_account_tokens
    where environment='sandbox' and app_account_token=token_id and tombstoned_at is null;
  perform 1 from atum.principals where id=owner_id and kind='human' and state='active' for no key update;
  if not found then raise exception 'apple_environment_mismatch'; end if;
  select * into quota from atum_private.apple_sandbox_allowlist where principal=owner_id and enabled for update;
  if not found then raise exception 'apple_environment_mismatch'; end if;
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
  select * into token from atum_private.apple_account_tokens
    where environment='sandbox' and app_account_token=token_id for share;
  if token.owner is distinct from owner_id or token.tombstoned_at is not null
    then raise exception 'apple_environment_mismatch'; end if;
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
      then t.state:='needs_support';
    else
      insert into atum_private.apple_sandbox_usage(principal) values(owner_id) on conflict do nothing;
      select credited_micro_protons into used from atum_private.apple_sandbox_usage where principal=owner_id for update;
      if product.paid_micro_protons+product.bonus_micro_protons>quota.lifetime_cap_micro_protons-used then
        raise exception 'apple_sandbox_cap_exceeded';
      end if;
      paid:=ledger.grant_apple_sandbox(owner_id,product.paid_micro_protons+product.bonus_micro_protons,
        'apple-sandbox:'||tx,'apple:sandbox:'||tx||':promo');
      update atum_private.apple_sandbox_usage set credited_micro_protons=credited_micro_protons+
        product.paid_micro_protons+product.bonus_micro_protons where principal=owner_id;
      update atum_private.apple_transactions set paid_micro_protons=0,
        bonus_micro_protons=product.paid_micro_protons+product.bonus_micro_protons,
        sandbox_micro_protons=product.paid_micro_protons+product.bonus_micro_protons,
        sandbox_operation=(paid->>'operation')::uuid where environment=p_environment and transaction_id=tx;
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
    'balances',case when response_state='credited' then ledger._balances(t.owner) else null end)
    || case when p_caller is null and p_notification is null and response_state='credited_to_other_account'
      then jsonb_build_object('creditApplied',not was_credited) else '{}'::jsonb end;
end $$;

commit;
