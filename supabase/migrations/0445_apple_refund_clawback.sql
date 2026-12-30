-- Apple refunds: exact original credit, debt allowed only for an authorized Apple adjustment.
-- Source-only migration. No historical refunds are applied by installation.
-- ACCESS EXCLUSIVE on apple_transactions for constant-default columns (no rewrite).
-- New-table FKs reference only Apple tables; no hot ledger table-level locks.
-- Exact _move legs and _record enforce ledger integrity without hot-table FKs;
-- function replacement takes catalog locks, not a rewrite/scan of hot ledger tables.
begin;
set local lock_timeout='5s';
set local statement_timeout='60s';

-- Refuse unknown edits to shared ledger functions instead of overwriting them.
do $preflight$
declare expected record;
begin
  for expected in select * from (values
    ('ledger.pgledger_check_account_balance_constraints(ledger.pgledger_accounts)','49b76074f3f730c53ac707f4d0475fcb'),
    ('ledger._lock(text[])','6199d1ed9d255f450b0bebca633a05b7'),
    ('ledger._move(uuid,text,text,ledger.transfer_request[])','c296588eaee24ee93eac6c5458dd6af9'),
    ('ledger.check_invariants()','418ce284552b5ce3f71bcb0cb5fd9c6f'),
    ('ledger._hold(uuid,bigint,text,text,ledger.principal_accounts)','f748283fc66b9198ac4b70d30dc2282a'),
    ('ledger.charge(uuid,bigint,text,text,text)','b7f442d3374a97a529a782d9f86baa3b'),
    ('ledger.charge_usage(uuid,text,text,text,bigint,timestamptz,timestamptz,text,text)','5b2be3ca48ee3e5966c7eaea619e7fbc'),
    ('atum.company_wallet_fund_from_member(uuid,uuid,jsonb)','508e6f3b789879c7eabafac45dde7f0d'),
    ('atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)','6386f400604769d4fc02d9379902db2e'),
    ('atum_private.apple_record_sandbox_transaction(text,uuid,jsonb,jsonb)','dd530e8d4e8a4a9036bab61431d497bc')
  ) x(signature,body_md5) loop
    if (select md5(prosrc) from pg_proc where oid=to_regprocedure(expected.signature)) is distinct from expected.body_md5 then
      raise exception '0445 refused: unexpected predecessor %',expected.signature;
    end if;
  end loop;
end $preflight$;

alter table atum_private.apple_transactions
  add column refund_event_at timestamptz,
  add column refund_count integer not null default 0,
  add column reinstate_count integer not null default 0,
  add constraint apple_refund_counts_nonnegative check(refund_count>=0 and reinstate_count>=0) not valid;
-- NOT VALID avoids an existing-row scan; existing values are the constant zero
-- default. PostgreSQL enforces the constraint on every subsequent insert/update.
comment on column atum_private.apple_checkout_settings.apple_checkout_enabled is
  '0445 implements refund clawback. Production remains closed pending a separate owner decision.';

-- Each adjustment is one balanced operation, even for a two-leg Production credit.
create table atum_private.apple_refund_adjustments (
  operation uuid primary key,
  environment text not null,
  transaction_id text not null,
  action text not null check(action in ('refund','reinstate')),
  ordinal integer not null check(ordinal>0),
  reference text not null unique,
  foreign key(environment,transaction_id) references atum_private.apple_transactions,
  unique(environment,transaction_id,action,ordinal)
);
create table atum_private.apple_refund_legs (
  operation uuid not null references atum_private.apple_refund_adjustments,
  account text not null,
  source text not null,
  amount bigint not null check(amount>0),
  primary key(operation,account)
);
create index apple_refund_legs_account on atum_private.apple_refund_legs(account);
create table atum_private.apple_refund_deliveries (
  notification_uuid uuid primary key references atum_private.apple_notifications,
  processed_at timestamptz not null default clock_timestamp()
);
alter table atum_private.apple_refund_adjustments enable row level security;
alter table atum_private.apple_refund_legs enable row level security;
alter table atum_private.apple_refund_deliveries enable row level security;
revoke all on atum_private.apple_refund_adjustments,atum_private.apple_refund_legs,
  atum_private.apple_refund_deliveries from public,anon,authenticated,service_role,ledger_service;

-- Keep allow_negative_balance=false on every principal account. Only the exact
-- cumulative Apple refund debt can relax the core constraint; held accounts stay >=0.
create function ledger._apple_refund_floor(p_account text) returns numeric
language sql stable set search_path=pg_catalog,pg_temp as $$
  select -coalesce(sum(case a.action when 'refund' then l.amount else -l.amount end),0)
  from atum_private.apple_refund_legs l join atum_private.apple_refund_adjustments a using(operation)
  where l.account=p_account
$$;
create or replace function ledger.pgledger_check_account_balance_constraints(account ledger.pgledger_accounts)
returns void language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  if not account.allow_negative_balance and account.balance<least(0,ledger._apple_refund_floor(account.id)) then
    raise exception 'Account (id=%, name=%) does not allow negative balance',account.id,account.name;
  end if;
  if not account.allow_positive_balance and account.balance>0 then
    raise exception 'Account (id=%, name=%) does not allow positive balance',account.id,account.name;
  end if;
end $$;

-- Trial spending is also associated with its owner's wallet. Credit/release and
-- expiry remain possible while in debt. Account locks are always one sorted union.
create function ledger._wallet_owners(p_ids text[]) returns setof uuid
language sql stable set search_path=pg_catalog,pg_temp as $$
  select principal from ledger.principal_accounts where paid=any(p_ids) or earned=any(p_ids) or promo=any(p_ids)
    or held_paid=any(p_ids) or held_earned=any(p_ids) or held_promo=any(p_ids)
  union select owner from ledger.cloud_trial_grants where available_account=any(p_ids) or held_account=any(p_ids)
$$;
create or replace function ledger._lock(p_ids text[]) returns void
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from ledger.pgledger_accounts where id in (
    select unnest(p_ids) union select unnest(ledger._ids(a)) from ledger.principal_accounts a
      where a.principal in (select ledger._wallet_owners(p_ids))) order by id for update;
end $$;

create or replace function ledger._move(p_op uuid,p_kind text,p_reference text,p_requests ledger.transfer_request[])
returns void language plpgsql set search_path=pg_catalog,pg_temp as $$
declare
  requests ledger.transfer_request[]:=array_remove(p_requests,null);
  adjustment atum_private.apple_refund_adjustments;
  a ledger.principal_accounts; before_total numeric; delta numeric;
begin
  if coalesce(cardinality(requests),0)=0 then return; end if;
  perform ledger._lock(array(select from_account_id from unnest(requests)
    union select to_account_id from unnest(requests)));
  select * into adjustment from atum_private.apple_refund_adjustments where operation=p_op;
  if found then
    -- A kind string is not permission to overdraw. Require an exact durable leg set,
    -- and refuse to execute the same operation twice even from an internal caller.
    if p_reference is distinct from adjustment.reference
      or p_kind is distinct from (case adjustment.action when 'refund' then 'reverse' else 'topup' end)
      or exists(select 1 from ledger.pgledger_transfers where metadata->>'operation'=p_op::text)
      or exists(
        (select from_account_id,to_account_id,amount from unnest(requests)
         except all select case adjustment.action when 'refund' then account else source end,
           case adjustment.action when 'refund' then source else account end,amount::numeric
           from atum_private.apple_refund_legs where operation=p_op)
        union all
        (select case adjustment.action when 'refund' then account else source end,
           case adjustment.action when 'refund' then source else account end,amount::numeric
           from atum_private.apple_refund_legs where operation=p_op
         except all select from_account_id,to_account_id,amount from unnest(requests))) then
      perform ledger._fail('ledger_invalid_argument');
    end if;
  else
    -- Generic operator reversals must not undo an Apple original or adjustment.
    if p_kind in ('reverse','claw_back') and (
      exists(select 1 from atum_private.apple_transactions where p_reference in
        (paid_operation::text,bonus_operation::text,sandbox_operation::text))
      or exists(select 1 from atum_private.apple_refund_adjustments where operation::text=p_reference)) then
      perform ledger._fail('ledger_not_reversible');
    end if;
    -- No ordinary debit may use the Apple debt floor, even when other buckets are positive.
    if exists(select 1 from ledger.pgledger_accounts acc join
      (select from_account_id,sum(amount) amount from unnest(requests) group by from_account_id) d
      on d.from_account_id=acc.id where not acc.allow_negative_balance and acc.balance-d.amount<0) then
      perform ledger._fail('ledger_insufficient_protons');
    end if;
    -- Closing an existing hold cannot debit available value. Allow any held
    -- destination (settlement or release), while gating all available sources.
    for a in select * from ledger.principal_accounts where principal in
        (select ledger._wallet_owners(array(select from_account_id from unnest(requests)))) loop
        if not exists(select 1 from unnest(requests) q
          where a.principal in(select ledger._wallet_owners(array[q.from_account_id]))
          and not (q.from_account_id in(a.held_paid,a.held_earned,a.held_promo) or exists(
              select 1 from ledger.cloud_trial_grants g where g.owner=a.principal
                and q.from_account_id=g.held_account))) then
          continue;
        end if;
        select sum(balance) into before_total from ledger.pgledger_accounts where id in(a.paid,a.earned,a.promo);
        select coalesce(sum(case when to_account_id in(a.paid,a.earned,a.promo) then amount else 0 end
          -case when from_account_id in(a.paid,a.earned,a.promo) then amount else 0 end),0)
          into delta from unnest(requests);
        if before_total<0 or before_total+delta<0 then perform ledger._fail('ledger_insufficient_protons'); end if;
    end loop;
  end if;
  perform ledger.pgledger_create_transfers(transfer_requests=>requests,event_at=>null::timestamptz,
    metadata=>jsonb_build_object('operation',p_op,'kind',p_kind,'reference',p_reference));
exception when raise_exception then
  if sqlerrm like '%does not allow negative balance%' then perform ledger._fail('ledger_insufficient_protons'); end if;
  raise;
end $$;

-- The notification and its ledger effect commit in the same transaction. A row
-- lock serializes app delivery, V2, daily reconciliation, and refund reversal.
create function atum.apple_refund_transaction(p_environment text,p_transaction_id text,p_notification_uuid uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  t atum_private.apple_transactions; n atum_private.apple_notifications;
  reversing boolean:=false; event_at timestamptz; revocation_at timestamptz;
  op uuid:=gen_random_uuid(); previous uuid; v_ordinal integer; ref text; kind text;
  requests ledger.transfer_request[]; expected bigint; actual bigint; r jsonb;
begin
  if p_environment is null or p_environment not in ('sandbox','production') or p_transaction_id is null
    or p_transaction_id !~ '^[0-9]{1,32}$' then raise exception 'apple_invalid'; end if;
  insert into atum_private.apple_transactions(environment,transaction_id)
    values(p_environment,p_transaction_id) on conflict do nothing;
  select * into t from atum_private.apple_transactions
    where environment=p_environment and transaction_id=p_transaction_id for update;
  if not found then raise exception 'apple_invalid'; end if;
  if p_notification_uuid is not null then
    select * into n from atum_private.apple_notifications where notification_uuid=p_notification_uuid;
    if not found or (n.environment,n.transaction_id) is distinct from (p_environment,p_transaction_id)
      or n.notification_type not in ('REFUND','REFUND_REVERSED') or n.signed_date is null then raise exception 'apple_invalid'; end if;
    if exists(select 1 from atum_private.apple_refund_deliveries where notification_uuid=p_notification_uuid)
      then return jsonb_build_object('recorded',true); end if;
    reversing:=n.notification_type='REFUND_REVERSED';
    revocation_at:=to_timestamp((n.evidence->'transaction'->>'revocationDate')::numeric/1000);
    event_at:=case when reversing then n.signed_date else coalesce(revocation_at,n.signed_date) end;
  else
    -- Daily reconciliation must persist verified revocation facts through v12 first.
    event_at:=to_timestamp((t.verified_facts->>'revocationDate')::numeric/1000);
    revocation_at:=event_at;
    if event_at is null then raise exception 'apple_invalid'; end if;
  end if;
  if t.refund_event_at is not null and event_at<=t.refund_event_at then return jsonb_build_object('recorded',true); end if;
  if reversing then
    -- A reversal before first delivery is retained, never a revocation.
    -- Leave received unchanged so a legitimate purchase can still credit.
    if t.state<>'revoked' or t.refund_count=t.reinstate_count or t.owner is null
      or exists(select 1 from atum_private.apple_account_tokens where environment=t.environment
        and app_account_token=t.app_account_token and tombstoned_at is not null) then
      return jsonb_build_object('recorded',true);
    end if;
    select operation into previous from atum_private.apple_refund_adjustments
      where environment=p_environment and transaction_id=p_transaction_id and action='refund' and ordinal=t.refund_count;
    if previous is null then return jsonb_build_object('recorded',true); end if;
    v_ordinal:=t.reinstate_count+1; kind:='topup';
  else
    if t.state='orphaned' then return jsonb_build_object('recorded',true); end if;
    if t.state='revoked' then return jsonb_build_object('recorded',true); end if;
    v_ordinal:=t.refund_count+1; kind:='reverse';
  end if;
  ref:='apple-'||p_environment||':'||p_transaction_id||case when reversing then ':reinstate:' else ':refund:' end||v_ordinal;
  expected:=coalesce(t.paid_micro_protons,0)+coalesce(t.bonus_micro_protons,0);
  if expected>0 then
    -- Serialize the complete sorted account union before preparing exact legs.
    -- Receipt tables deliberately have no foreign keys into hot ledger tables.
    if reversing then
      perform ledger._lock(array(select unnest(array[l.account,l.source])
        from atum_private.apple_refund_legs l where l.operation=previous));
    else
      perform ledger._lock(array(select unnest(array[x.from_account_id,x.to_account_id])
        from ledger.pgledger_transfers x where x.metadata->>'operation' in
          (t.paid_operation::text,t.bonus_operation::text,t.sandbox_operation::text)));
    end if;
    insert into atum_private.apple_refund_adjustments values(op,p_environment,p_transaction_id,
      case when reversing then 'reinstate' else 'refund' end,v_ordinal,ref);
    if reversing then
      insert into atum_private.apple_refund_legs select op,account,source,amount
        from atum_private.apple_refund_legs where operation=previous;
    else
      -- Reuse 0190's original-transfer authority; do not depend on held migration
      -- 0190 or its capped claw_back primitive. Never consult today's catalogue.
      insert into atum_private.apple_refund_legs
        select op,x.to_account_id,x.from_account_id,sum(x.amount)::bigint
        from ledger.pgledger_transfers x where x.metadata->>'operation' in
          (t.paid_operation::text,t.bonus_operation::text,t.sandbox_operation::text)
        group by x.to_account_id,x.from_account_id;
    end if;
    select sum(amount) into actual from atum_private.apple_refund_legs where operation=op;
    if actual is distinct from expected or exists(select 1 from atum_private.apple_refund_legs l
      where l.operation=op and (l.account not in(select unnest(array[a.paid,a.promo])
        from ledger.principal_accounts a where a.principal=t.owner)
        or l.source not in(select account from ledger.system_accounts where name in('topup_apple','promo','topup_apple_sandbox')))) then
      raise exception 'apple_credit_invariant';
    end if;
    select array_agg(ledger._tr(case when reversing then source else account end,
      case when reversing then account else source end,amount) order by account) into requests
      from atum_private.apple_refund_legs where operation=op;
    perform ledger._move(op,kind,ref,requests);
    r:=jsonb_build_object('operation',op,'amount',actual,'reference',ref);
    perform ledger._record(op,kind,ref,ledger._fingerprint(jsonb_build_array(ref)),t.owner,ref,r);
  end if;
  update atum_private.apple_transactions set state=case when reversing then 'credited' else 'revoked' end,
    refund_event_at=event_at,revocation_date=case when reversing then null else coalesce(revocation_at,event_at) end,
    refund_count=case when not reversing and expected>0 then v_ordinal else refund_count end,
    reinstate_count=case when reversing then v_ordinal else reinstate_count end,
    refund_paid_micro_protons=case when reversing then 0 else coalesce(paid_micro_protons,0) end,
    refund_bonus_micro_protons=case when reversing then 0 else coalesce(bonus_micro_protons,0) end,
    refund_shortfall_micro_protons=0,updated_at=clock_timestamp()
    where environment=p_environment and transaction_id=p_transaction_id;
  if p_notification_uuid is not null then
    insert into atum_private.apple_refund_deliveries(notification_uuid) values(p_notification_uuid) on conflict do nothing;
  end if;
  -- Notices returning early remain retained and undelivered. Drain the newest
  -- opposite event strictly after this effect, in either direction. This covers
  -- R1, R2, delayed S1 as well as a reversal delivered before its refund.
  if not reversing then
    select * into n from atum_private.apple_notifications x
      where x.environment=p_environment and x.transaction_id=p_transaction_id
        and x.notification_type='REFUND_REVERSED' and x.signed_date>event_at
        and not exists(select 1 from atum_private.apple_refund_deliveries d where d.notification_uuid=x.notification_uuid)
      order by x.signed_date desc limit 1;
    if found then perform atum.apple_refund_transaction(p_environment,p_transaction_id,n.notification_uuid); end if;
  else
    select * into n from atum_private.apple_notifications x
      where x.environment=p_environment and x.transaction_id=p_transaction_id
        and x.notification_type='REFUND'
        and coalesce(to_timestamp((x.evidence->'transaction'->>'revocationDate')::numeric/1000),x.signed_date)>event_at
        and not exists(select 1 from atum_private.apple_refund_deliveries d where d.notification_uuid=x.notification_uuid)
      order by coalesce(to_timestamp((x.evidence->'transaction'->>'revocationDate')::numeric/1000),x.signed_date) desc limit 1;
    if found then perform atum.apple_refund_transaction(p_environment,p_transaction_id,n.notification_uuid); end if;
  end if;
  return jsonb_build_object('recorded',true);
end $$;

-- Serialize Sandbox admission/state changes without excluding the KEY SHARE
-- locks that ledger operation/receipt foreign keys take on the same principal.
-- FOR UPDATE here deadlocks with refunds (Apple transaction -> principal FK)
-- and spending (account rows -> principal FK). NO KEY UPDATE still conflicts
-- with state updates, token erasure and other credits; no principal key changes.
create or replace function atum_private.apple_record_sandbox_transaction(p_environment text,p_caller uuid,p_transaction jsonb,p_notification jsonb default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  tx text:=p_transaction->>'transactionId'; t atum_private.apple_transactions;
  token atum_private.apple_account_tokens; product atum_private.apple_products;
  owner_id uuid; token_id uuid; purchased timestamptz; paid jsonb; bonus jsonb;
  was_credited boolean:=false; response_state text; n uuid; refund_only boolean:=false;
  a ledger.principal_accounts; quota atum_private.apple_sandbox_allowlist; used bigint;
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
  -- Malformed or absent binding is a durable support outcome for a real payment.
  if coalesce(p_transaction->>'appAccountToken','') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' then
    token_id:=(p_transaction->>'appAccountToken')::uuid;
    select owner into owner_id from atum_private.apple_account_tokens where environment=p_environment and app_account_token=token_id;
    if owner_id is not null then perform 1 from atum.principals where id=owner_id for no key update; end if;
    select * into token from atum_private.apple_account_tokens where environment=p_environment and app_account_token=token_id for share;
    owner_id:=token.owner;
  end if;
  insert into atum_private.apple_transactions(environment,transaction_id) values(p_environment,tx) on conflict do nothing;
  select * into t from atum_private.apple_transactions where environment=p_environment and transaction_id=tx for update;
  was_credited:=t.state='credited';
  if refund_only and t.state='needs_support' then
    update atum_private.apple_transactions set state='revoked',updated_at=clock_timestamp(),
      revocation_date=coalesce(to_timestamp((p_transaction->>'revocationDate')::numeric/1000),clock_timestamp())
      where environment=p_environment and transaction_id=tx;
    return jsonb_build_object('recorded',true);
  end if;
  if t.state='received' then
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
    'balances',case when response_state='credited' then ledger._balances(t.owner) else null end);
end $$;

-- Preserve the credit/allowlist/quota implementation behind the refund wrapper.
alter function atum.apple_record_transaction_v12(text,text,uuid,jsonb,jsonb) rename to apple_record_transaction_pre_refunds;
revoke all on function atum.apple_record_transaction_pre_refunds(text,text,uuid,jsonb,jsonb) from public,anon,authenticated,service_role;
create function atum.apple_record_transaction_v12(p_server_environment text,p_environment text,p_caller uuid,
  p_transaction jsonb,p_notification jsonb default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare tx text:=p_transaction->>'transactionId'; n uuid; t atum_private.apple_transactions; refund boolean;
begin
  if p_server_environment is null or p_server_environment not in('sandbox','production') or p_environment is null
    or p_environment not in('sandbox','production') or (p_environment='production' and p_server_environment<>'production')
    then raise exception 'apple_environment_mismatch'; end if;
  refund:=coalesce(p_notification->>'notificationType' in('REFUND','REFUND_REVERSED'),false)
    or (p_notification is null and p_transaction->>'revocationDate' is not null);
  if not refund then return atum.apple_record_transaction_pre_refunds(p_server_environment,p_environment,p_caller,p_transaction,p_notification); end if;
  if tx is null or tx !~ '^[0-9]{1,32}$' then raise exception 'apple_invalid'; end if;
  if p_transaction->>'environment' is distinct from (case p_environment when 'sandbox' then 'Sandbox' else 'Production' end)
    then raise exception 'apple_environment_mismatch'; end if;
  -- Refunds create no purchase credit: accept verified notices even after allowlist
  -- removal or deletion. They never rebind an existing transaction's owner.
  insert into atum_private.apple_transactions(environment,transaction_id) values(p_environment,tx) on conflict do nothing;
  select * into t from atum_private.apple_transactions where environment=p_environment and transaction_id=tx for update;
  if p_notification is not null then
    n:=(p_notification->>'notificationUUID')::uuid;
    insert into atum_private.apple_notifications(notification_uuid,environment,notification_type,transaction_id,signed_date,evidence)
      values(n,p_environment,p_notification->>'notificationType',tx,to_timestamp((p_notification->>'signedDate')::numeric/1000),
        (p_notification-'notificationUUID')||jsonb_build_object('transaction',p_transaction-'appAccountToken')) on conflict do nothing;
  else
    update atum_private.apple_transactions set verified_facts=verified_facts||jsonb_build_object('revocationDate',p_transaction->'revocationDate')
      where environment=p_environment and transaction_id=tx;
  end if;
  perform atum.apple_refund_transaction(p_environment,tx,n);
  if p_notification is not null then return jsonb_build_object('recorded',true); end if;
  select * into t from atum_private.apple_transactions where environment=p_environment and transaction_id=tx;
  return jsonb_build_object('transactionId',tx,'state',case when t.state='credited' then 'already_credited'
    when t.state='orphaned' then 'needs_support' else t.state end,'finish',true,'credited',null,'balances',null);
end $$;
-- SQL wrappers may retain a resolved OID: bind the legacy entry point explicitly.
create or replace function atum.apple_record_transaction(p_environment text,p_caller uuid,p_transaction jsonb,p_notification jsonb default null)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum.apple_record_transaction_v12(p_environment,p_environment,p_caller,p_transaction,p_notification)
$$;

-- Allocate only positive buckets once the net wallet has recovered.
create or replace function ledger._hold(p_principal uuid, p_amount bigint, p_purpose text, p_key text, p_accounts ledger.principal_accounts)
returns jsonb language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  fp text := ledger._fingerprint(jsonb_build_array('hold', p_principal, p_amount, p_purpose));
  op uuid := gen_random_uuid();
  hold_id uuid := gen_random_uuid();
  a ledger.principal_accounts;
  r jsonb;
  b_promo bigint; b_earned bigint; b_paid bigint;
  f_promo bigint; f_earned bigint; f_paid bigint; rest bigint;
begin
  if p_amount is null or p_amount <= 0 or p_purpose is null or p_purpose not in ('usage', 'purchase') then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  r := ledger._replay('hold', p_key, fp);
  if r is not null then return r; end if;
  if p_accounts.principal is distinct from p_principal then
    perform ledger._fail('ledger_unknown_principal');
  end if;
  a := ledger._existing(p_principal);
  if a is distinct from p_accounts then perform ledger._fail('ledger_unknown_principal'); end if;
  perform ledger._lock(ledger._ids(a));
  select balance into b_promo from ledger.pgledger_accounts where id = a.promo;
  select balance into b_earned from ledger.pgledger_accounts where id = a.earned;
  select balance into b_paid from ledger.pgledger_accounts where id = a.paid;
  if b_promo + b_earned + b_paid < p_amount then perform ledger._fail('ledger_insufficient_protons'); end if;
  -- Spend order: promo, then earned, then paid.
  f_promo := least(p_amount,greatest(b_promo,0));
  rest := p_amount - f_promo;
  f_earned := least(rest,greatest(b_earned,0));
  f_paid := rest - f_earned;
  perform ledger._move(op, 'hold', hold_id::text, array[
    ledger._tr(a.promo, a.held_promo, f_promo),
    ledger._tr(a.earned, a.held_earned, f_earned),
    ledger._tr(a.paid, a.held_paid, f_paid)]);
  r := jsonb_build_object('operation', op, 'kind', 'hold', 'hold', hold_id, 'principal', p_principal,
    'purpose', p_purpose, 'amount', p_amount,
    'breakdown', jsonb_build_object('promo', f_promo, 'earned', f_earned, 'paid', f_paid),
    'balances', ledger._balances(p_principal));
  perform ledger._record(op, 'hold', p_key, fp, p_principal, hold_id::text, r);
  insert into ledger.holds (id, principal, purpose, amount, from_promo, from_earned, from_paid, opened_by)
  values (hold_id, p_principal, p_purpose, p_amount, f_promo, f_earned, f_paid, op);
  return r;
end $$;

-- Allocate only positive buckets once the net wallet has recovered.
create or replace function ledger.charge(p_principal uuid, p_amount bigint, p_kind text, p_reference text, p_key text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  fp text := ledger._fingerprint(jsonb_build_array('charge', p_principal, p_amount, p_kind));
  op uuid := gen_random_uuid();
  a ledger.principal_accounts;
  usage text := ledger._system('usage');
  r jsonb;
  b_promo bigint; b_earned bigint; b_paid bigint;
  c_promo bigint; c_earned bigint; c_paid bigint; rest bigint;
begin
  if p_amount is null or p_amount <= 0 or p_kind is null
      or p_kind not in ('agent_hire', 'agent_hire_renewal', 'usage_storage', 'usage_email')
      or p_reference is null or length(p_reference) not between 1 and 200 then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  r := ledger._replay(p_kind, p_key, fp);
  if r is not null then return r; end if;
  if p_kind in ('agent_hire', 'agent_hire_renewal') then
    a := ledger._accounts(p_principal);
  else
    a := ledger._usage_accounts(p_principal);
  end if;
  if a.principal is not null then
    perform ledger._lock(ledger._ids(a) || usage);
    select balance into b_promo from ledger.pgledger_accounts where id = a.promo;
    select balance into b_earned from ledger.pgledger_accounts where id = a.earned;
    select balance into b_paid from ledger.pgledger_accounts where id = a.paid;
  end if;
  if a.principal is null or b_promo + b_earned + b_paid < p_amount then
    raise exception 'ledger_insufficient_protons' using errcode = 'P0001',
      detail = jsonb_build_object('price_protons', p_amount / 1000000,
        'price_micro_protons', p_amount)::text;
  end if;
  c_promo := least(p_amount,greatest(b_promo,0));
  rest := p_amount - c_promo;
  c_earned := least(rest,greatest(b_earned,0));
  c_paid := rest - c_earned;
  perform ledger._move(op, p_kind, p_reference, array[
    ledger._tr(a.promo, usage, c_promo),
    ledger._tr(a.earned, usage, c_earned),
    ledger._tr(a.paid, usage, c_paid)]);
  r := jsonb_build_object('operation', op, 'kind', p_kind, 'principal', p_principal, 'amount', p_amount,
    'breakdown', jsonb_build_object('promo', c_promo, 'earned', c_earned, 'paid', c_paid),
    'reference', p_reference, 'balances', ledger._balances(p_principal));
  return ledger._record(op, p_kind, p_key, fp, p_principal, p_reference, r);
end $$;

-- Allocate only positive buckets once the net wallet has recovered.
create or replace function atum.company_wallet_fund_from_member(p_actor uuid,p_company uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  v_request uuid; v_amount bigint; v_role text; v_key text; v_fp text;
  prior ledger.company_member_transfers; t ledger.company_member_transfers;
  a ledger.principal_accounts; c ledger.principal_accounts;
  b_promo bigint; b_paid bigint; f_promo bigint; f_paid bigint;
  op uuid:=gen_random_uuid(); r jsonb;
begin
  -- Shape. Whole Protons only, 1 to 1,000,000 per transfer; the client names no
  -- bucket, payer, actor or company in the body.
  if p_actor is null or p_company is null or p_input is null or jsonb_typeof(p_input)<>'object'
    or jsonb_typeof(p_input->'schemaVersion') is distinct from 'number' or p_input->>'schemaVersion'<>'2'
    or jsonb_typeof(p_input->'requestId') is distinct from 'string'
    or p_input->>'requestId' !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'protons') is distinct from 'number'
    or p_input->>'protons' !~ '^[1-9][0-9]{0,6}$'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('schemaVersion','requestId','protons')) then
    raise exception 'matrix_invalid';
  end if;
  v_amount:=(p_input->>'protons')::bigint;
  if v_amount>1000000 then raise exception 'matrix_invalid';end if;
  v_amount:=v_amount*1000000;
  v_request:=(p_input->>'requestId')::uuid;

  -- Authority before any money lock or balance read: the active owner or an active
  -- admin of a live company. Members, outsiders and retired companies: matrix_denied.
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if v_role not in ('owner','admin') then raise exception 'matrix_denied';end if;

  -- One request at a time; an exact repeat returns the recorded transfer.
  v_key:='company-member-transfer:'||v_request::text;
  perform pg_advisory_xact_lock(hashtextextended(v_key,392));
  select * into prior from ledger.company_member_transfers where request=v_request;
  if found then
    if (prior.actor,prior.company,prior.amount) is distinct from (p_actor,p_company,v_amount) then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return atum_private.company_member_transfer_projection(prior);
  end if;

  -- The workspace row lock retirement and the last member's leave take FOR UPDATE
  -- (0390). Liveness and the role are re-read under it: a leave, removal or retirement
  -- that commits first refuses this transfer; one that waits sees the funded wallet.
  perform 1 from atum_private.company_workspaces w join atum.principals o on o.id=w.principal
    where w.principal=p_company and w.retired_at is null and o.kind='organization' and o.state='active'
    for share of w;
  if not found then raise exception 'matrix_denied';end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if v_role not in ('owner','admin') then raise exception 'matrix_denied';end if;

  select * into a from ledger.principal_accounts where principal=p_actor;
  if not found then perform ledger._fail('ledger_insufficient_protons');end if;
  c:=atum_private.company_ledger_accounts_for_credit(p_company);
  perform ledger._lock(array[a.promo,a.paid,c.promo,c.paid]);
  select balance into strict b_promo from ledger.pgledger_accounts where id=a.promo;
  select balance into strict b_paid from ledger.pgledger_accounts where id=a.paid;
  if b_promo+b_paid<v_amount then perform ledger._fail('ledger_insufficient_protons');end if;
  -- Promo first, then paid; each lands in the company's bucket of the same kind.
  f_promo:=least(v_amount,greatest(b_promo,0));
  f_paid:=v_amount-f_promo;
  perform ledger._move(op,'company_member_transfer',p_company::text,array[
    ledger._tr(a.promo,c.promo,f_promo),
    ledger._tr(a.paid,c.paid,f_paid)]);
  v_fp:=ledger._fingerprint(jsonb_build_array('company_member_transfer',p_actor,p_company,v_amount));
  r:=jsonb_build_object('operation',op,'kind','company_member_transfer','principal',p_actor,
    'company',p_company,'role',v_role,'amount',v_amount,
    'breakdown',jsonb_build_object('promo',f_promo,'paid',f_paid),
    'balances',ledger._balances(p_actor));
  perform ledger._record(op,'company_member_transfer',v_key,v_fp,p_actor,p_company::text,r);
  insert into ledger.company_member_transfers(request,actor,role,company,amount,from_promo,from_paid,operation)
    values(v_request,p_actor,v_role,p_company,v_amount,f_promo,f_paid,op)
    returning * into t;
  return atum_private.company_member_transfer_projection(t);
end $$;

create or replace function ledger.charge_usage(p_payer uuid, p_payer_kind text, p_category text, p_unit text,
  p_quantity bigint, p_usage_start timestamptz, p_usage_end timestamptz, p_source text, p_key text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  fp text := ledger._fingerprint(jsonb_build_array('usage_line', p_payer, p_payer_kind, p_category, p_unit,
    p_quantity, ledger._usage_time(p_usage_start), ledger._usage_time(p_usage_end), p_source));
  v_kind text;
  r ledger.usage_rates;
  l ledger.usage_lines;
  a ledger.principal_accounts;
  v_id uuid := gen_random_uuid();
  v_cost bigint; v_available bigint := 0; v_charged bigint;
  v_charge jsonb;
begin
  if p_payer is null or p_payer_kind is null or p_payer_kind not in ('personal', 'company')
     or p_category is null or p_category not in ('agent_home_storage', 'drive_storage', 'invite_email')
     or p_unit is null or p_quantity is null or p_quantity not between 0 and 9007199254740991
     or p_usage_start is null or p_usage_end is null or p_usage_end <= p_usage_start
     or p_source is null or p_source !~ '^[a-z_]+:[A-Za-z0-9._:-]{1,160}$'
     or p_key is null or p_key !~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,159}$' then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  perform pg_advisory_xact_lock(hashtextextended('ledger.usage_line:' || p_key, 0));
  select * into l from ledger.usage_lines where idempotency_key = p_key;
  if found then
    if l.fingerprint <> fp then perform ledger._fail('ledger_idempotency_conflict'); end if;
    return jsonb_build_object('v', 1, 'state', 'recorded', 'line', ledger._usage_line_json(l));
  end if;
  select kind into v_kind from atum.principals where id = p_payer;
  if (p_payer_kind = 'personal' and v_kind is distinct from 'human')
     or (p_payer_kind = 'company' and (v_kind is distinct from 'organization'
       or not exists (select 1 from atum_private.company_workspaces where principal = p_payer))) then
    perform ledger._fail('usage_payer_mismatch');
  end if;
  perform ledger._usage_rate_lock(p_category, false);
  r := ledger._usage_rate_at(p_category, p_usage_start);
  if r.revision is null then perform ledger._fail('usage_rate_missing'); end if;
  if r.unit <> p_unit then perform ledger._fail('ledger_invalid_argument'); end if;
  v_cost := ledger._usage_price(p_quantity, r);
  -- Less than one micro-Proton of usage moves nothing and records nothing.
  if v_cost = 0 then return jsonb_build_object('v', 1, 'state', 'nothing_due', 'line', null); end if;
  a := ledger._existing(p_payer);
  if a.principal is not null then
    perform ledger._lock(ledger._ids(a) || ledger._system('usage'));
    select coalesce(sum(balance), 0)::bigint into v_available from ledger.pgledger_accounts
      where id in (a.promo, a.earned, a.paid);
  end if;
  if v_available<0 then perform ledger._fail('ledger_insufficient_protons'); end if;
  v_charged := least(v_cost, v_available);
  if v_charged > 0 then
    v_charge := ledger.charge(p_payer, v_charged,
      case p_category when 'invite_email' then 'usage_email' else 'usage_storage' end,
      'usage-line:' || v_id::text, 'usage:' || p_key);
  end if;
  insert into ledger.usage_lines (id, idempotency_key, fingerprint, payer, payer_kind, category, unit, quantity,
    usage_start, usage_end, source_reference, rate_revision, funding, cost_micro_protons, charged_micro_protons,
    covered_micro_protons, shortfall_micro_protons, promo_micro_protons, earned_micro_protons,
    paid_micro_protons, operation)
  values (v_id, p_key, fp, p_payer, p_payer_kind, p_category, p_unit, p_quantity, p_usage_start, p_usage_end,
    p_source, r.revision, 'wallet', v_cost, v_charged, 0, v_cost - v_charged,
    coalesce((v_charge->'breakdown'->>'promo')::bigint, 0), coalesce((v_charge->'breakdown'->>'earned')::bigint, 0),
    coalesce((v_charge->'breakdown'->>'paid')::bigint, 0), (v_charge->>'operation')::uuid)
  returning * into l;
  return jsonb_build_object('v', 1, 'state', 'recorded', 'line', ledger._usage_line_json(l));
end $$;

create or replace function ledger.check_invariants()
returns table (check_name text, ok boolean, detail text)
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select 'balanced', s = 0, 'sum=' || s
  from (select coalesce(sum(balance), 0) as s from ledger.pgledger_accounts where currency = 'PROTON_MICRO') x
  union all
  select 'only_apple_refund_debt', n = 0, 'accounts=' || n
  from (select count(*) as n from ledger.principal_accounts pa
        join ledger.pgledger_accounts acc on acc.id = any (ledger._ids(pa)) where acc.balance < least(0,ledger._apple_refund_floor(acc.id))) x
  union all
  select 'revenue_non_negative', n = 0, 'accounts=' || n
  from (select count(*) as n from ledger.system_accounts sa
        join ledger.pgledger_accounts acc on acc.id = sa.account
        where sa.name in ('commission', 'usage') and acc.balance < 0) x
  union all
  select 'held_matches_open_holds', n = 0, 'principals=' || n
  from (
    select count(*) as n from ledger.principal_accounts pa
    left join lateral (
      select coalesce(sum(from_paid), 0) as paid, coalesce(sum(from_earned), 0) as earned,
             coalesce(sum(from_promo), 0) as promo
      from ledger.holds h where h.principal = pa.principal and h.state = 'open'
    ) oh on true
    where (select balance from ledger.pgledger_accounts where id = pa.held_paid) <> oh.paid
       or (select balance from ledger.pgledger_accounts where id = pa.held_earned) <> oh.earned
       or (select balance from ledger.pgledger_accounts where id = pa.held_promo) <> oh.promo
  ) x
  union all
  -- Callers settle or release within minutes; an older open hold means one crashed in between.
  select 'holds_resolved_within_1h', n = 0, 'stale=' || n
  from (select count(*) as n from ledger.holds where state = 'open' and created_at < now() - interval '1 hour') x
$$;

create or replace function atum.matrix_wallet_history(p_owner uuid,p_limit integer,p_before_at timestamptz,p_before_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare a ledger.principal_accounts; result jsonb;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active';
  if not found then raise exception 'matrix_denied'; end if;
  if p_limit is null or p_limit not between 1 and 101 or (p_before_at is null)<>(p_before_id is null) then raise exception 'matrix_invalid'; end if;
  select * into a from ledger.principal_accounts where principal=p_owner;
  if not found then return '[]'::jsonb; end if;
  with holds as (
    select h.id,h.created_at at,h.purpose kind,case h.state when 'open' then 'pending' when 'settled' then 'charged' else 'released' end status,
      case h.state when 'open' then -h.amount when 'settled' then -h.charged else 0 end amount,
      case when h.purpose='purchase' and h.state='settled' then c.reference end reference,h.closed_at
    from ledger.holds h left join ledger.operations c on c.id=h.closed_by where h.principal=p_owner
      and (p_before_at is null or (h.created_at,h.id)<(p_before_at,p_before_id))
  ), operation_moves as (
    select (t.metadata->>'operation')::uuid id,max(e.created_at) at,
      case t.metadata->>'kind' when 'topup' then 'topup' when 'grant_promo' then 'grant'
        when 'settle_purchase' then 'sale' when 'agent_hire' then 'agent_hire'
        when 'agent_hire_renewal' then 'agent_hire_renewal'
        when 'company_member_transfer' then 'company_transfer' else 'reversal' end kind,
      'completed' status,sum(e.amount)::bigint amount,max(t.metadata->>'reference') reference,null::timestamptz closed_at
    from ledger.pgledger_entries e join ledger.pgledger_transfers t on t.id=e.transfer_id
    where e.account_id in(a.paid,a.earned,a.promo) and t.metadata->>'kind' in
      ('topup','grant_promo','settle_purchase','reverse','agent_hire','agent_hire_renewal','company_member_transfer')
    group by t.metadata->>'operation',t.metadata->>'kind'
  ), classified as (
    select *,case when kind in ('topup','grant') and reference ~ '^apple-(production|sandbox):[0-9]{1,32}$'
      then reference end apple_reference from operation_moves
  ), moved as (
    select id,at,kind,status,amount,reference,closed_at from classified where apple_reference is null
    union all
    -- Collapse both Production legs (or the single Sandbox leg) before pagination.
    -- The newest underlying operation supplies a deterministic time/id cursor.
    select (array_agg(id order by at desc,id desc))[1],max(at),'topup','completed',
      sum(amount)::bigint,null::text,null::timestamptz
    from classified where apple_reference is not null group by apple_reference
  ), activity as (select * from holds union all select * from moved where p_before_at is null or (at,id)<(p_before_at,p_before_id))
  select coalesce(jsonb_agg(jsonb_build_object('id',x.id,'at',x.at,'kind',x.kind,'status',x.status,
    'amount',x.amount,'reference',case when x.reference ~ '^apple-(production|sandbox):' then null else x.reference end,'closed_at',x.closed_at) order by x.at desc,x.id desc),'[]'::jsonb)
    into result from(select * from activity order by at desc,id desc limit p_limit)x;
  return result;
end $$;

revoke all on function ledger._apple_refund_floor(text),ledger._wallet_owners(text[]),
  ledger._lock(text[]),ledger._move(uuid,text,text,ledger.transfer_request[]),
  ledger.pgledger_check_account_balance_constraints(ledger.pgledger_accounts),
  atum.apple_refund_transaction(text,text,uuid),atum.apple_record_transaction_v12(text,text,uuid,jsonb,jsonb)
  from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.apple_refund_transaction(text,text,uuid),
  atum.apple_record_transaction_v12(text,text,uuid,jsonb,jsonb) to service_role;
commit;
