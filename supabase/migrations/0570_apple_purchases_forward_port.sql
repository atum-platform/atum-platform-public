-- Forward-port the Apple catalogue, token and Sandbox machinery from 0439/0440.
-- Install private credit functions now and publish the transaction RPC with 0571's
-- refund fence. Preserve all existing catalogue, bindings, usage and receipts.
begin;
set local lock_timeout='5s';
set local statement_timeout='60s';

-- Both Apple funding sources use existing system-account and operation kinds.
-- On complete history the constraint already admits both and no ledger DDL runs.
do $install$
declare names text;
begin
  select pg_get_constraintdef(oid) into strict names from pg_constraint
    where conrelid='ledger.system_accounts'::regclass and conname='system_accounts_name_check';
  if position('''topup_apple_sandbox''' in names)=0 then
    alter table ledger.system_accounts drop constraint system_accounts_name_check;
    alter table ledger.system_accounts add constraint system_accounts_name_check
      check(name in ('topup','topup_apple','topup_apple_sandbox','promo','commission','usage'));
  end if;
end $install$;
insert into ledger.system_accounts(name,account)
select source, (ledger.pgledger_create_account('system:'||source,'PROTON_MICRO',true,false)).id
from (values ('topup_apple'),('topup_apple_sandbox')) as sources(source)
where not exists(select 1 from ledger.system_accounts where name=source);

create table if not exists atum_private.apple_checkout_settings (
  environment text primary key check(environment in ('sandbox','production')),
  apple_checkout_enabled boolean not null default false,
  -- Refund clawback exists in 0445. Production remains closed pending a separate owner decision.
  -- Keep this constraint until that separate decision and its rollout are approved.
  check(environment='sandbox' or not apple_checkout_enabled)
);
insert into atum_private.apple_checkout_settings values('sandbox',true),('production',false)
  on conflict(environment) do nothing;
-- Both known histories have this CHECK. Refuse a widened or unvalidated gate.
do $install$ begin
  if not exists(select 1 from pg_constraint where conrelid='atum_private.apple_checkout_settings'::regclass
    and contype='c' and convalidated
    and pg_get_expr(conbin,conrelid) = '((environment = ''sandbox''::text) OR (NOT apple_checkout_enabled))') then
    raise exception '0570 refused: production Apple checkout gate missing';
  end if;
end $install$;
create table if not exists atum_private.apple_products (
  environment text not null references atum_private.apple_checkout_settings,
  product_id text not null check(product_id ~ '^com[.]atum[.]mobile[.]protons[.][a-z0-9_]{1,40}$'),
  pack_id text not null check(pack_id ~ '^[a-z0-9_]{1,40}$'),
  paid_micro_protons bigint not null check(paid_micro_protons between 1 and 9007199254740991),
  bonus_micro_protons bigint not null check(bonus_micro_protons between 0 and 9007199254740991-paid_micro_protons),
  enabled boolean not null default false,
  catalog_version integer not null check(catalog_version>0),
  enabled_from timestamptz not null default now(),
  disabled_at timestamptz,
  primary key(environment,product_id)
);
insert into atum_private.apple_products(environment,product_id,pack_id,paid_micro_protons,bonus_micro_protons,enabled,catalog_version)
select e,'com.atum.mobile.protons.'||p.suffix,p.pack,p.paid,p.bonus,e='sandbox',1
from (values('sandbox'),('production')) env(e),
(values('100k','pack_100k',95000000000::bigint,5000000000::bigint),
       ('500k','pack_500k',395000000000::bigint,105000000000::bigint)) p(suffix,pack,paid,bonus)
on conflict(environment,product_id) do nothing;
update atum_private.apple_products set enabled=false where environment='production' and enabled;

-- Product amounts/identity are immutable. Disabling preserves purchase-time eligibility.
-- Retired IDs cannot be re-enabled; a changed pack needs a new permanent Apple ID.
create or replace function atum_private.apple_product_guard() returns trigger language plpgsql
set search_path=pg_catalog,pg_temp as $$
begin
  if (new.environment,new.product_id,new.pack_id,new.paid_micro_protons,new.bonus_micro_protons,new.enabled_from)
    is distinct from (old.environment,old.product_id,old.pack_id,old.paid_micro_protons,old.bonus_micro_protons,old.enabled_from)
    or (old.disabled_at is not null and new.enabled) then raise exception 'apple_catalog_immutable'; end if;
  new.disabled_at:=old.disabled_at;
  if old.enabled and not new.enabled then new.disabled_at:=clock_timestamp(); end if;
  return new;
end $$;
create or replace trigger apple_product_guard before update on atum_private.apple_products
for each row execute function atum_private.apple_product_guard();

create table if not exists atum_private.apple_account_tokens (
  environment text not null references atum_private.apple_checkout_settings,
  app_account_token uuid not null default gen_random_uuid(),
  owner uuid references atum.principals(id),
  tombstoned_at timestamptz,
  created_at timestamptz not null default now(),
  primary key(environment,app_account_token), unique(environment,owner), unique(app_account_token),
  check(owner is not null or tombstoned_at is not null)
);
create table if not exists atum_private.apple_transactions (
  environment text not null references atum_private.apple_checkout_settings,
  transaction_id text not null check(transaction_id ~ '^[0-9]{1,32}$'),
  original_transaction_id text,
  product_id text,
  app_account_token uuid,
  owner uuid references atum.principals(id),
  state text not null default 'received' check(state in ('received','credited','revoked','needs_support','orphaned')),
  purchase_date timestamptz,
  revocation_date timestamptz,
  paid_micro_protons bigint check(paid_micro_protons>=0),
  bonus_micro_protons bigint check(bonus_micro_protons>=0),
  sandbox_micro_protons bigint check(sandbox_micro_protons>0),
  sandbox_operation uuid unique references ledger.operations(id),
  paid_operation uuid unique references ledger.operations(id),
  bonus_operation uuid unique references ledger.operations(id),
  support_reason text,
  verified_facts jsonb not null default '{}'::jsonb,
  -- Phase 2 can record actual clawback and Atum-absorbed losses without changing credits.
  refund_paid_micro_protons bigint not null default 0 check(refund_paid_micro_protons>=0),
  refund_bonus_micro_protons bigint not null default 0 check(refund_bonus_micro_protons>=0),
  refund_shortfall_micro_protons bigint not null default 0 check(refund_shortfall_micro_protons>=0),
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  primary key(environment,transaction_id),
  constraint apple_transactions_credit_source_check check(state<>'credited' or
  (owner is not null and ((environment='production' and paid_operation is not null and sandbox_operation is null)
    or (environment='sandbox' and paid_operation is null and bonus_operation is null and sandbox_operation is not null
      and paid_micro_protons is not null and sandbox_micro_protons is not null and bonus_micro_protons is not null
      and paid_micro_protons=0 and bonus_micro_protons=sandbox_micro_protons))))
);
create table if not exists atum_private.apple_notifications (
  notification_uuid uuid primary key,
  environment text not null references atum_private.apple_checkout_settings,
  notification_type text not null,
  transaction_id text,
  signed_date timestamptz,
  -- Verified decoded evidence only, never JWS or appAccountToken. Phase 2 replay input.
  evidence jsonb not null,
  received_at timestamptz not null default now()
);
create index if not exists apple_notifications_transaction on atum_private.apple_notifications(environment,transaction_id);

-- A dev database may contain 0439 alone. Do not reclassify any paid Sandbox
-- credit as promo or reset the quota. Such a database needs operator recovery.
do $install$ begin
  if not exists(select 1 from pg_constraint where conrelid='atum_private.apple_transactions'::regclass
    and conname='apple_transactions_credit_source_check') then
    if exists(select 1 from atum_private.apple_transactions where environment='sandbox' and paid_operation is not null) then
      raise exception '0570 refuses legacy paid Sandbox credits';
    end if;
    alter table atum_private.apple_transactions
      add column if not exists sandbox_micro_protons bigint check(sandbox_micro_protons>0),
      add column if not exists sandbox_operation uuid unique references ledger.operations(id),
      drop constraint if exists apple_transactions_check,
      add constraint apple_transactions_credit_source_check check(state<>'credited' or
        (owner is not null and ((environment='production' and paid_operation is not null and sandbox_operation is null)
          or (environment='sandbox' and paid_operation is null and bonus_operation is null and sandbox_operation is not null
            and paid_micro_protons is not null and sandbox_micro_protons is not null and bonus_micro_protons is not null
            and paid_micro_protons=0 and bonus_micro_protons=sandbox_micro_protons))));
  end if;
end $install$;

create or replace function atum_private.apple_transaction_guard() returns trigger language plpgsql
set search_path=pg_catalog,pg_temp as $$
begin
  if old.state<>new.state and not (
    (old.state='received' and new.state in ('credited','revoked','needs_support','orphaned')) or
    (old.state='credited' and new.state='revoked') or
    (old.state='revoked' and (new.state='credited' or
      (new.state='received' and old.paid_operation is null and old.sandbox_operation is null))) or
    (old.state='needs_support' and new.state in ('credited','revoked'))
  ) then raise exception 'apple_invalid_transition'; end if;
  if (old.environment,old.transaction_id) is distinct from (new.environment,new.transaction_id)
    then raise exception 'apple_identity_immutable'; end if;
  return new;
end $$;
create or replace trigger apple_transaction_guard before update on atum_private.apple_transactions
for each row execute function atum_private.apple_transaction_guard();
create or replace function atum_private.apple_token_guard() returns trigger language plpgsql
set search_path=pg_catalog,pg_temp as $$
begin
  if (old.environment,old.app_account_token) is distinct from (new.environment,new.app_account_token)
    or (old.owner is distinct from new.owner and not(new.owner is null and new.tombstoned_at is not null))
    or (old.tombstoned_at is not null and new.tombstoned_at is distinct from old.tombstoned_at)
    then raise exception 'apple_token_immutable'; end if;
  return new;
end $$;
create or replace trigger apple_token_guard before update on atum_private.apple_account_tokens
for each row execute function atum_private.apple_token_guard();

-- Operator erasure seam; lock order matches issuance/credit: principal, token, transaction.
create or replace function atum_private.apple_tombstone_account(p_owner uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum.principals where id=p_owner and state<>'active' for update;
  if not found then raise exception 'matrix_denied'; end if;
  update atum_private.apple_account_tokens set tombstoned_at=coalesce(tombstoned_at,clock_timestamp()),owner=null where owner=p_owner;
end $$;
create table if not exists atum_private.apple_sandbox_allowlist (
  principal uuid primary key references atum.principals(id),
  added_by text not null check(length(added_by) between 1 and 128),
  reason text not null check(length(reason) between 1 and 500),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  enabled boolean not null default true,
  lifetime_cap_micro_protons bigint not null default 1000000000000
    check(lifetime_cap_micro_protons between 1 and 9007199254740991)
);
create table if not exists atum_private.apple_sandbox_usage (
  principal uuid primary key references atum.principals(id),
  credited_micro_protons bigint not null default 0 check(credited_micro_protons>=0)
);
alter table atum_private.apple_sandbox_allowlist enable row level security;
alter table atum_private.apple_sandbox_usage enable row level security;
revoke all on atum_private.apple_sandbox_allowlist,atum_private.apple_sandbox_usage from public,anon,authenticated,service_role;
create or replace function atum_private.operator_apple_sandbox_allowlist(p_principal uuid,p_added_by text,p_reason text,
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
create or replace function atum.apple_sandbox_eligible(p_owner uuid default null,p_token uuid default null) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.apple_sandbox_allowlist a join atum.principals p on p.id=a.principal
    where a.enabled and p.state='active' and p.kind='human' and
      ((p_token is null and p_owner=p.id) or (p_owner is null and exists(select 1 from atum_private.apple_account_tokens t
        where t.environment='sandbox' and t.app_account_token=p_token and t.owner=p.id and t.tombstoned_at is null))))
$$;
-- Selection is account-based: this function has no knowledge of the device's StoreKit environment.
-- Clients MUST compare the returned catalogue environment with StoreKit before offering Buy;
-- an allowlisted account can also run on a Production StoreKit device.
create or replace function atum.apple_purchase_context(p_owner uuid,p_server_environment text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare allowed boolean;
begin
  if p_server_environment is null or p_server_environment not in ('sandbox','production') then raise exception 'apple_invalid'; end if;
  if not exists(select 1 from atum.principals where id=p_owner and kind='human' and state='active') then raise exception 'matrix_denied'; end if;
  allowed:=atum.apple_sandbox_eligible(p_owner,null);
  return jsonb_build_object('environment',case when allowed then 'sandbox' else p_server_environment end,'sandboxAllowed',allowed);
end $$;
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

create or replace function atum.apple_products(p_environment text) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('catalogVersion',coalesce((select max(catalog_version) from atum_private.apple_products
    where environment=p_environment),1),'environment',s.environment,'checkoutOpen',s.apple_checkout_enabled,
    'products',coalesce((select jsonb_agg(jsonb_build_object('productId',product_id,'packId',pack_id,
      'paidMicroProtons',paid_micro_protons,'bonusMicroProtons',bonus_micro_protons) order by product_id)
      from atum_private.apple_products where environment=p_environment and enabled),'[]'::jsonb))
  from atum_private.apple_checkout_settings s where s.environment=p_environment
$$;

create or replace function atum_private.apple_account_token_d1(p_owner uuid,p_environment text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t atum_private.apple_account_tokens;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if not exists(select 1 from atum_private.apple_checkout_settings where environment=p_environment and apple_checkout_enabled)
    then raise exception 'apple_checkout_closed'; end if;
  insert into atum_private.apple_account_tokens(environment,owner) values(p_environment,p_owner)
    on conflict(environment,owner) do nothing;
  select * into t from atum_private.apple_account_tokens where environment=p_environment and owner=p_owner;
  if t.tombstoned_at is not null then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('appAccountToken',t.app_account_token);
end $$;

create or replace function atum.apple_account_token(p_owner uuid,p_environment text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_environment='sandbox' and not atum.apple_sandbox_eligible(p_owner,null) then raise exception 'apple_environment_mismatch'; end if;
  return atum_private.apple_account_token_d1(p_owner,p_environment);
end $$;

-- Refund ingestion needs the same principal -> token lock order as purchase
-- delivery, but does not admit a Sandbox purchase or consume its allowance.
create or replace function atum_private.apple_lock_refund_binding(p_environment text,p_token text)
returns atum_private.apple_account_tokens language plpgsql set search_path=pg_catalog,pg_temp as $$
declare
  token_id uuid; owner_id uuid; binding atum_private.apple_account_tokens;
begin
  if coalesce(p_token,'') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' then return null; end if;
  token_id:=p_token::uuid;
  select owner into owner_id from atum_private.apple_account_tokens
    where environment=p_environment and app_account_token=token_id and tombstoned_at is null;
  perform 1 from atum.principals where id=owner_id and kind='human' and state='active' for share;
  if not found then return null; end if;
  select * into binding from atum_private.apple_account_tokens
    where environment=p_environment and app_account_token=token_id for share;
  if binding.owner is distinct from owner_id or binding.tombstoned_at is not null then return null; end if;
  return binding;
end $$;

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
      or p_transaction->>'storefront' is distinct from 'VNM'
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

create or replace function ledger.grant_apple_sandbox(p_principal uuid,p_amount bigint,p_reference text,p_key text) returns jsonb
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
    'balances',case when response_state='credited' then ledger._balances(t.owner) else null end);
end $$;

create or replace function atum.apple_record_transaction_pre_refunds(p_server_environment text,p_environment text,p_caller uuid,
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

-- The tombstone seam is private. The D2 lane owns the aggregate eraser and its
-- current controller/deletion fencing. Keep its wrapper chain untouched.
alter table atum_private.apple_checkout_settings enable row level security;
alter table atum_private.apple_products enable row level security;
alter table atum_private.apple_account_tokens enable row level security;
alter table atum_private.apple_transactions enable row level security;
alter table atum_private.apple_notifications enable row level security;
revoke all on atum_private.apple_checkout_settings,atum_private.apple_products,atum_private.apple_account_tokens,
  atum_private.apple_transactions,atum_private.apple_notifications,atum_private.apple_sandbox_allowlist,
  atum_private.apple_sandbox_usage from public,anon,authenticated,service_role,ledger_service;
revoke all on function ledger.topup_apple(uuid,bigint,text,text),ledger.grant_apple_sandbox(uuid,bigint,text,text),
  atum_private.apple_product_guard(),atum_private.apple_transaction_guard(),atum_private.apple_token_guard(),
  atum_private.apple_tombstone_account(uuid),atum_private.operator_apple_sandbox_allowlist(uuid,text,text,boolean,bigint),
  atum_private.apple_account_token_d1(uuid,text),atum_private.apple_lock_refund_binding(text,text),
  atum_private.apple_record_transaction_d1(text,uuid,jsonb,jsonb),
  atum_private.apple_record_sandbox_transaction(text,uuid,jsonb,jsonb),
  atum.apple_record_transaction_pre_refunds(text,text,uuid,jsonb,jsonb),
  atum.apple_products(text),atum.apple_account_token(uuid,text),atum.apple_sandbox_eligible(uuid,uuid),
  atum.apple_purchase_context(uuid,text) from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.apple_products(text),atum.apple_account_token(uuid,text),
  atum.apple_sandbox_eligible(uuid,uuid),atum.apple_purchase_context(uuid,text) to service_role;
commit;
