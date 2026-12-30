-- Internal spending units. Never reinterpret provider micro-USD as Protons.
-- Checkout defaults closed; catalog/ledger are account-owned server authority.
create table atum_private.proton_commercial_settings (
  singleton boolean primary key default true check(singleton),
  checkout_enabled boolean not null default false,
  spending_ready boolean not null default false,
  terms_version text,
  checkout_origin text,
  check (not checkout_enabled or coalesce((spending_ready and length(terms_version) > 0
    and checkout_origin ~ '^https://[a-zA-Z0-9.-]+(:[0-9]+)?$'), false))
);
insert into atum_private.proton_commercial_settings(singleton) values(true);
create table atum_private.proton_packages (
  id text primary key,
  amount_vnd bigint not null check(amount_vnd > 0),
  paid_protons bigint not null check(paid_protons > 0),
  bonus_protons bigint not null check(bonus_protons >= 0),
  active boolean not null default true
);
insert into atum_private.proton_packages(id,amount_vnd,paid_protons,bonus_protons) values
  ('protons-100k',95000,95000,5000), ('protons-500k',395000,395000,105000);
create table atum_private.proton_wallets (
  user_id uuid primary key references auth.users(id),
  balance_protons bigint not null default 0 check(balance_protons >= 0),
  funded boolean not null default false
);
create sequence atum_private.proton_order_codes start with 9000000000 maxvalue 9007199254740991;
create table atum_private.proton_orders (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id),
  idempotency_key uuid not null,
  package_id text not null references atum_private.proton_packages(id),
  amount_vnd bigint not null check(amount_vnd > 0),
  paid_protons bigint not null check(paid_protons > 0),
  bonus_protons bigint not null check(bonus_protons >= 0),
  order_code bigint not null unique default nextval('atum_private.proton_order_codes'),
  status text not null default 'creating' check(status in ('creating','pending','paid','cancelled','expired')),
  creation_claimed boolean not null default false,
  provider_id text unique,
  checkout_url text,
  checkout_origin text not null,
  terms_version text not null,
  created_at timestamptz not null default now(),
  paid_at timestamptz,
  unique(user_id,idempotency_key)
);
create unique index proton_one_unresolved_order on atum_private.proton_orders(user_id)
  where status in ('creating','pending');
create index proton_order_history on atum_private.proton_orders(user_id,created_at desc);
create table atum_private.proton_ledger (
  id bigint generated always as identity primary key,
  user_id uuid not null references atum_private.proton_wallets(user_id),
  order_id uuid not null unique references atum_private.proton_orders(id),
  paid_protons bigint not null check(paid_protons > 0),
  bonus_protons bigint not null check(bonus_protons >= 0),
  created_at timestamptz not null default now()
);
create trigger proton_ledger_append_only before update or delete on atum_private.proton_ledger
  for each row execute function atum.guard_action_append_only();
alter table atum_private.proton_commercial_settings enable row level security;
alter table atum_private.proton_packages enable row level security;
alter table atum_private.proton_wallets enable row level security;
alter table atum_private.proton_orders enable row level security;
alter table atum_private.proton_ledger enable row level security;
revoke all on atum_private.proton_commercial_settings,atum_private.proton_packages,
  atum_private.proton_wallets,atum_private.proton_orders,atum_private.proton_ledger
  from public,anon,authenticated,service_role;
revoke all on sequence atum_private.proton_order_codes,atum_private.proton_ledger_id_seq
  from public,anon,authenticated,service_role;

create function atum_private.proton_order_projection(row_value atum_private.proton_orders)
returns jsonb language sql stable set search_path='' as $$
  select jsonb_build_object('id',row_value.id,'package_id',row_value.package_id,
    'amount_vnd',row_value.amount_vnd,'paid_protons',row_value.paid_protons,
    'bonus_protons',row_value.bonus_protons,'total_protons',row_value.paid_protons+row_value.bonus_protons,
    'order_code',row_value.order_code,'status',row_value.status,'checkout_url',row_value.checkout_url,
    'created_at',row_value.created_at,'paid_at',row_value.paid_at);
$$;

create function atum.desktop_proton_wallet(target_user_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare wallet atum_private.proton_wallets%rowtype; settings atum_private.proton_commercial_settings%rowtype;
begin
  if not atum.public_managed_subject_eligible(target_user_id) then raise exception 'denied' using errcode='42501'; end if;
  select * into wallet from atum_private.proton_wallets where user_id=target_user_id;
  select * into settings from atum_private.proton_commercial_settings where singleton;
  return jsonb_build_object('balance_protons',coalesce(wallet.balance_protons,0),
    'funded',coalesce(wallet.funded,false),'checkout_enabled',settings.checkout_enabled,
    'packages',(select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'amount_vnd',p.amount_vnd,
      'paid_protons',p.paid_protons,'bonus_protons',p.bonus_protons,'total_protons',p.paid_protons+p.bonus_protons)
      order by p.amount_vnd),'[]') from atum_private.proton_packages p where p.active),
    'orders',(select coalesce(jsonb_agg(atum_private.proton_order_projection(o) order by o.created_at desc),'[]')
      from (select * from atum_private.proton_orders where user_id=target_user_id order by created_at desc limit 20) o));
end;
$$;
create function atum.desktop_proton_order(target_user_id uuid,target_order_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare order_row atum_private.proton_orders%rowtype;
begin
  if not atum.public_managed_subject_eligible(target_user_id) then raise exception 'denied' using errcode='42501'; end if;
  select * into order_row from atum_private.proton_orders where id=target_order_id and user_id=target_user_id;
  if order_row.id is null then raise exception 'not_found' using errcode='P0002'; end if;
  return atum_private.proton_order_projection(order_row);
end;
$$;
create function atum.desktop_create_proton_order(target_user_id uuid,target_package_id text,target_idempotency_key uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare order_row atum_private.proton_orders%rowtype; package atum_private.proton_packages%rowtype;
  settings atum_private.proton_commercial_settings%rowtype;
begin
  if not atum.public_managed_subject_eligible(target_user_id) then raise exception 'denied' using errcode='42501'; end if;
  if target_idempotency_key is null then raise exception 'invalid_request' using errcode='22023'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('atum.proton-order:'||target_user_id::text,0));
  select * into order_row from atum_private.proton_orders where user_id=target_user_id and idempotency_key=target_idempotency_key;
  if order_row.id is not null then
    if order_row.package_id <> target_package_id then raise exception 'idempotency_conflict' using errcode='22023'; end if;
    return atum_private.proton_order_projection(order_row);
  end if;
  select * into settings from atum_private.proton_commercial_settings where singleton;
  if not settings.checkout_enabled then raise exception 'checkout_unavailable' using errcode='55000'; end if;
  select * into package from atum_private.proton_packages where id=target_package_id and active;
  if package.id is null then raise exception 'invalid_request' using errcode='22023'; end if;
  if exists(select 1 from atum_private.proton_orders where user_id=target_user_id and status in ('creating','pending')) then
    raise exception 'order_pending' using errcode='55000';
  end if;
  insert into atum_private.proton_orders(user_id,idempotency_key,package_id,amount_vnd,paid_protons,bonus_protons,checkout_origin,terms_version)
    values(target_user_id,target_idempotency_key,package.id,package.amount_vnd,package.paid_protons,package.bonus_protons,settings.checkout_origin,settings.terms_version)
    returning * into order_row;
  return atum_private.proton_order_projection(order_row);
end;
$$;
create function atum.claim_proton_order_creation(target_order_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare order_row atum_private.proton_orders%rowtype; claimed boolean := false;
begin
  select * into order_row from atum_private.proton_orders where id=target_order_id for update;
  if order_row.id is null then raise exception 'not_found' using errcode='P0002'; end if;
  if not order_row.creation_claimed and order_row.status='creating' then
    if not (select checkout_enabled from atum_private.proton_commercial_settings where singleton) then
      raise exception 'checkout_unavailable' using errcode='55000';
    end if;
    update atum_private.proton_orders set creation_claimed=true where id=target_order_id returning * into order_row;
    claimed := true;
  end if;
  return jsonb_build_object('claimed',claimed,'order',atum_private.proton_order_projection(order_row)
    || jsonb_build_object('provider_id',order_row.provider_id,'checkout_origin',order_row.checkout_origin));
end;
$$;
-- Webhook lookup is service-only and returns no owner or payer information.
create function atum.proton_order_for_provider(target_order_code bigint)
returns jsonb language sql stable security definer set search_path='' as $$
  select atum_private.proton_order_projection(o) from atum_private.proton_orders o where o.order_code=target_order_code;
$$;
create function atum.record_proton_payment(target_order_code bigint,target_provider_id text,
  target_amount_vnd bigint,target_status text,target_checkout_url text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare order_row atum_private.proton_orders%rowtype;
begin
  if target_provider_id is null or target_provider_id !~ '^[a-zA-Z0-9_-]{1,128}$'
    or target_status is null or target_status not in ('pending','paid','cancelled','expired') then
    raise exception 'invalid_payment' using errcode='22023';
  end if;
  if target_checkout_url is not null and target_checkout_url <> 'https://pay.payos.vn/web/'||target_provider_id then
    raise exception 'invalid_payment' using errcode='22023';
  end if;
  select * into order_row from atum_private.proton_orders where order_code=target_order_code for update;
  if order_row.id is null then raise exception 'not_found' using errcode='P0002'; end if;
  if target_amount_vnd is null or order_row.amount_vnd <> target_amount_vnd
    or (order_row.provider_id is not null and order_row.provider_id <> target_provider_id) then
    raise exception 'payment_mismatch' using errcode='22023';
  end if;
  if order_row.status='paid' then return atum_private.proton_order_projection(order_row); end if;
  -- Paid evidence wins even if an earlier cancellation/expiry arrived first.
  if target_status='paid' then
    insert into atum_private.proton_wallets(user_id) values(order_row.user_id) on conflict do nothing;
    perform 1 from atum_private.proton_wallets where user_id=order_row.user_id for update;
    insert into atum_private.proton_ledger(user_id,order_id,paid_protons,bonus_protons)
      values(order_row.user_id,order_row.id,order_row.paid_protons,order_row.bonus_protons);
    update atum_private.proton_wallets set balance_protons=balance_protons+order_row.paid_protons+order_row.bonus_protons,
      funded=true where user_id=order_row.user_id;
  elsif order_row.status in ('cancelled','expired') then
    return atum_private.proton_order_projection(order_row);
  end if;
  update atum_private.proton_orders set status=target_status,provider_id=target_provider_id,
    checkout_url=coalesce(target_checkout_url,checkout_url),paid_at=case when target_status='paid' then now() else null end
    where id=order_row.id returning * into order_row;
  return atum_private.proton_order_projection(order_row);
end;
$$;
revoke all on function atum_private.proton_order_projection(atum_private.proton_orders)
  from public,anon,authenticated,service_role;
revoke all on function atum.desktop_proton_wallet(uuid),atum.desktop_proton_order(uuid,uuid),
  atum.desktop_create_proton_order(uuid,text,uuid),atum.claim_proton_order_creation(uuid),
  atum.record_proton_payment(bigint,text,bigint,text,text),atum.proton_order_for_provider(bigint)
  from public,anon,authenticated,service_role;
grant execute on function atum.desktop_proton_wallet(uuid),atum.desktop_proton_order(uuid,uuid),
  atum.desktop_create_proton_order(uuid,text,uuid),atum.claim_proton_order_creation(uuid),
  atum.record_proton_payment(bigint,text,bigint,text,text),atum.proton_order_for_provider(bigint) to service_role;
