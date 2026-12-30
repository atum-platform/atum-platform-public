-- Owner amendment 2026-11-10: TestFlight/App Review on production, promo-only Sandbox.
-- No operator entries, Production checkout enablement, refund execution or deployment.
begin;
set local lock_timeout='10s';
do $$ begin
  if exists(select 1 from atum_private.apple_transactions where environment='sandbox' and paid_operation is not null) then
    raise exception '0440 refuses legacy Sandbox paid credits; isolated reset or explicit operator recovery required';
  end if;
end $$;
alter table ledger.system_accounts drop constraint system_accounts_name_check;
alter table ledger.system_accounts add constraint system_accounts_name_check
  check(name in ('topup','topup_apple','topup_apple_sandbox','promo','commission','usage'));
insert into ledger.system_accounts(name,account) values('topup_apple_sandbox',
  (select id from ledger.pgledger_create_account('system:topup_apple_sandbox','PROTON_MICRO',true,false)));
create table atum_private.apple_sandbox_allowlist (
  principal uuid primary key references atum.principals(id),
  added_by text not null check(length(added_by) between 1 and 128),
  reason text not null check(length(reason) between 1 and 500),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  enabled boolean not null default true,
  lifetime_cap_micro_protons bigint not null default 1000000000000
    check(lifetime_cap_micro_protons between 1 and 9007199254740991)
);
create table atum_private.apple_sandbox_usage (
  principal uuid primary key references atum.principals(id),
  credited_micro_protons bigint not null default 0 check(credited_micro_protons>=0)
);
alter table atum_private.apple_sandbox_allowlist enable row level security;
alter table atum_private.apple_sandbox_usage enable row level security;
revoke all on atum_private.apple_sandbox_allowlist,atum_private.apple_sandbox_usage from public,anon,authenticated,service_role;
create function atum_private.operator_apple_sandbox_allowlist(p_principal uuid,p_added_by text,p_reason text,
  p_enabled boolean default true,p_lifetime_cap_micro_protons bigint default 1000000000000) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum.principals where id=p_principal and kind='human' for update;
  if not found then raise exception 'matrix_denied'; end if;
  insert into atum_private.apple_sandbox_allowlist(principal,added_by,reason,enabled,lifetime_cap_micro_protons)
    values(p_principal,p_added_by,p_reason,p_enabled,p_lifetime_cap_micro_protons)
  on conflict(principal) do update set added_by=excluded.added_by,reason=excluded.reason,enabled=excluded.enabled,
    lifetime_cap_micro_protons=excluded.lifetime_cap_micro_protons,updated_at=clock_timestamp();
  -- Usage is deliberately separate: disable/re-enable and cap changes never reset lifetime issuance.
end $$;
create function atum.apple_sandbox_eligible(p_owner uuid default null,p_token uuid default null) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.apple_sandbox_allowlist a join atum.principals p on p.id=a.principal
    where a.enabled and p.state='active' and p.kind='human' and
      ((p_token is null and p_owner=p.id) or (p_owner is null and exists(select 1 from atum_private.apple_account_tokens t
        where t.environment='sandbox' and t.app_account_token=p_token and t.owner=p.id and t.tombstoned_at is null))))
$$;
-- Selection is account-based: this function has no knowledge of the device's StoreKit environment.
-- Clients MUST compare the returned catalogue environment with StoreKit before offering Buy;
-- an allowlisted account can also run on a Production StoreKit device.
create function atum.apple_purchase_context(p_owner uuid,p_server_environment text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare allowed boolean;
begin
  if p_server_environment is null or p_server_environment not in ('sandbox','production') then raise exception 'apple_invalid'; end if;
  if not exists(select 1 from atum.principals where id=p_owner and kind='human' and state='active') then raise exception 'matrix_denied'; end if;
  allowed:=atum.apple_sandbox_eligible(p_owner,null);
  return jsonb_build_object('environment',case when allowed then 'sandbox' else p_server_environment end,'sandboxAllowed',allowed);
end $$;
alter function atum.apple_account_token(uuid,text) set schema atum_private;
alter function atum_private.apple_account_token(uuid,text) rename to apple_account_token_d1;
revoke all on function atum_private.apple_account_token_d1(uuid,text) from public,anon,authenticated,service_role;
create function atum.apple_account_token(p_owner uuid,p_environment text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_environment='sandbox' and not atum.apple_sandbox_eligible(p_owner,null) then raise exception 'apple_environment_mismatch'; end if;
  return atum_private.apple_account_token_d1(p_owner,p_environment);
end $$;
alter table atum_private.apple_transactions add column sandbox_micro_protons bigint check(sandbox_micro_protons>0);
alter table atum_private.apple_transactions add column sandbox_operation uuid unique references ledger.operations(id);
alter table atum_private.apple_transactions drop constraint apple_transactions_check;
alter table atum_private.apple_transactions add constraint apple_transactions_credit_source_check check(state<>'credited' or
  (owner is not null and ((environment='production' and paid_operation is not null and sandbox_operation is null)
    or (environment='sandbox' and paid_operation is null and bonus_operation is null and sandbox_operation is not null
      and paid_micro_protons is not null and sandbox_micro_protons is not null and bonus_micro_protons is not null
      and paid_micro_protons=0 and bonus_micro_protons=sandbox_micro_protons))));
create function ledger.grant_apple_sandbox(p_principal uuid,p_amount bigint,p_reference text,p_key text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  fp text:=ledger._fingerprint(jsonb_build_array('grant_apple_sandbox',p_principal,p_amount,p_reference));
  op uuid:=gen_random_uuid(); a ledger.principal_accounts; r jsonb;
begin
  if p_amount is null or p_amount<=0 or p_reference is null or p_reference !~ '^apple-sandbox:[0-9]{1,32}$'
    then perform ledger._fail('ledger_invalid_argument'); end if;
  r:=ledger._replay('grant_promo',p_key,fp); if r is not null then return r; end if;
  a:=ledger._accounts(p_principal);
  perform ledger._lock(array[ledger._system('topup_apple_sandbox'),a.promo]);
  perform ledger._move(op,'grant_promo',p_reference,array[ledger._tr(ledger._system('topup_apple_sandbox'),a.promo,p_amount)]);
  r:=jsonb_build_object('operation',op,'kind','grant_promo','source','topup_apple_sandbox','environment','sandbox',
    'principal',p_principal,'amount',p_amount,'reason',p_reference,'balances',ledger._balances(p_principal));
  return ledger._record(op,'grant_promo',p_key,fp,p_principal,p_reference,r);
end $$;
-- The old service signature remains callable, but can never bypass the amendment.
alter function atum.apple_record_transaction(text,uuid,jsonb,jsonb) set schema atum_private;
alter function atum_private.apple_record_transaction(text,uuid,jsonb,jsonb) rename to apple_record_transaction_d1;
revoke all on function atum_private.apple_record_transaction_d1(text,uuid,jsonb,jsonb) from public,anon,authenticated,service_role;
create function atum_private.apple_record_sandbox_transaction(p_environment text,p_caller uuid,p_transaction jsonb,p_notification jsonb default null)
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
  perform 1 from atum.principals where id=owner_id and kind='human' and state='active' for update;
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
    if owner_id is not null then perform 1 from atum.principals where id=owner_id for update; end if;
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

create function atum.apple_record_transaction_v12(p_server_environment text,p_environment text,p_caller uuid,
  p_transaction jsonb,p_notification jsonb default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_server_environment is null or p_server_environment not in ('production','sandbox') or p_environment is null
    or p_environment not in ('production','sandbox') or (p_environment='production' and p_server_environment<>'production')
    then raise exception 'apple_environment_mismatch'; end if;
  if p_environment='production' then
    return atum_private.apple_record_transaction_d1(p_environment,p_caller,p_transaction,p_notification);
  end if;
  if p_transaction is null and p_notification is not null and p_notification->>'notificationType' not in
    ('ONE_TIME_CHARGE','REFUND','REFUND_REVERSED') then
    -- Signed metadata-only notices (including TEST) never admit a Sandbox transaction or credit.
    return atum_private.apple_record_transaction_d1(p_environment,p_caller,null,p_notification);
  end if;
  return atum_private.apple_record_sandbox_transaction(p_environment,p_caller,p_transaction,p_notification);
end $$;
create function atum.apple_record_transaction(p_environment text,p_caller uuid,p_transaction jsonb,p_notification jsonb default null)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum.apple_record_transaction_v12(p_environment,p_environment,p_caller,p_transaction,p_notification)
$$;
revoke all on function atum_private.operator_apple_sandbox_allowlist(uuid,text,text,boolean,bigint),
  atum.apple_sandbox_eligible(uuid,uuid),atum.apple_purchase_context(uuid,text),atum.apple_account_token(uuid,text),
  ledger.grant_apple_sandbox(uuid,bigint,text,text),atum_private.apple_record_sandbox_transaction(text,uuid,jsonb,jsonb),
  atum.apple_record_transaction_v12(text,text,uuid,jsonb,jsonb),atum.apple_record_transaction(text,uuid,jsonb,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.apple_sandbox_eligible(uuid,uuid),atum.apple_purchase_context(uuid,text),
  atum.apple_account_token(uuid,text),atum.apple_record_transaction_v12(text,text,uuid,jsonb,jsonb),
  atum.apple_record_transaction(text,uuid,jsonb,jsonb) to service_role;
create or replace function ledger.topup_apple(p_principal uuid,p_amount bigint,p_reference text,p_key text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  fp text:=ledger._fingerprint(jsonb_build_array('topup_apple',p_principal,p_amount,p_reference));
  op uuid:=gen_random_uuid(); a ledger.principal_accounts; r jsonb;
begin
  if p_amount is null or p_amount<=0 or p_reference !~ '^apple-production:[0-9]{1,32}$'
    or p_reference is null then perform ledger._fail('ledger_invalid_argument'); end if;
  r:=ledger._replay('topup',p_key,fp); if r is not null then return r; end if;
  a:=ledger._accounts(p_principal);
  perform pg_advisory_xact_lock(hashtextextended('ledger.topup:'||p_reference,0));
  if exists(select 1 from ledger.operations where kind='topup' and reference=p_reference)
    then perform ledger._fail('ledger_duplicate_reference'); end if;
  perform ledger._lock(array[ledger._system('topup_apple'),a.paid]);
  perform ledger._move(op,'topup',p_reference,array[ledger._tr(ledger._system('topup_apple'),a.paid,p_amount)]);
  r:=jsonb_build_object('operation',op,'kind','topup','source','topup_apple','principal',p_principal,
    'amount',p_amount,'reference',p_reference,'balances',ledger._balances(p_principal));
  return ledger._record(op,'topup',p_key,fp,p_principal,p_reference,r);
end $$;

-- User history is a projection only: ledger entries and operations are unchanged.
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
    'amount',x.amount,'reference',x.reference,'closed_at',x.closed_at) order by x.at desc,x.id desc),'[]'::jsonb)
    into result from(select * from activity order by at desc,id desc limit p_limit)x;
  return result;
end $$;
-- Preserve existing service-only access, including the isolated native test seam.
revoke all on function atum.matrix_wallet_history(uuid,integer,timestamptz,uuid) from public,anon,authenticated;
grant execute on function atum.matrix_wallet_history(uuid,integer,timestamptz,uuid) to service_role;

commit;
