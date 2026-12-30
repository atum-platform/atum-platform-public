-- Matrix-native PayOS Proton checkout (G2-02·CM).
--
-- This is deliberately separate from the retired desktop checkout tables in
-- 0106: those rows belong to auth.users and atum_private.proton_wallets.  A
-- Matrix top-up belongs to the already resolved atum.principals owner and the
-- only balance it can credit is the existing ledger paid/promo account pair.
-- The single transaction in matrix_proton_topup_record_payment records both
-- provenance buckets, so a replay or an out-of-order provider read cannot
-- create a partial or duplicate credit.

create table atum_private.matrix_proton_topup_packs (
  id text primary key check (id in ('protons-100k', 'protons-500k')),
  amount_vnd bigint not null check (amount_vnd > 0),
  paid_micro_protons bigint not null check (paid_micro_protons > 0),
  bonus_micro_protons bigint not null check (bonus_micro_protons >= 0),
  active boolean not null default true,
  check (
    (id = 'protons-100k' and amount_vnd = 95000 and paid_micro_protons = 95000 * 1000000::bigint
      and bonus_micro_protons = 5000 * 1000000::bigint)
    or (id = 'protons-500k' and amount_vnd = 395000 and paid_micro_protons = 395000 * 1000000::bigint
      and bonus_micro_protons = 105000 * 1000000::bigint)
  )
);
insert into atum_private.matrix_proton_topup_packs
  (id, amount_vnd, paid_micro_protons, bonus_micro_protons)
values
  ('protons-100k', 95000, 95000 * 1000000::bigint, 5000 * 1000000::bigint),
  ('protons-500k', 395000, 395000 * 1000000::bigint, 105000 * 1000000::bigint);

create function atum_private.matrix_proton_topup_pack_guard() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if tg_op = 'DELETE' or (new.id, new.amount_vnd, new.paid_micro_protons, new.bonus_micro_protons)
    is distinct from (old.id, old.amount_vnd, old.paid_micro_protons, old.bonus_micro_protons) then
    raise exception 'matrix_proton_topup_pack_immutable' using errcode = 'P0001';
  end if;
  return new;
end $$;
create trigger matrix_proton_topup_pack_guard before update or delete on atum_private.matrix_proton_topup_packs
  for each row execute function atum_private.matrix_proton_topup_pack_guard();

create table atum_private.matrix_proton_topup_orders (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals(id) on delete restrict,
  idempotency_key uuid not null,
  pack_id text not null references atum_private.matrix_proton_topup_packs(id),
  amount_vnd bigint not null check (amount_vnd > 0),
  paid_micro_protons bigint not null check (paid_micro_protons > 0),
  bonus_micro_protons bigint not null check (bonus_micro_protons >= 0),
  order_code bigint not null unique default nextval('atum_private.proton_order_codes'),
  status text not null default 'creating' check (status in ('creating', 'pending', 'paid', 'cancelled', 'expired')),
  creation_claimed boolean not null default false,
  creation_expires_at timestamptz,
  checkout_origin text not null check (checkout_origin ~ '^https://[A-Za-z0-9.-]+(:[0-9]+)?$'),
  provider_id text unique check (provider_id is null or provider_id ~ '^[A-Za-z0-9_-]{1,128}$'),
  checkout_url text,
  payment_qr_code text check (payment_qr_code is null or (length(payment_qr_code) between 1 and 1024 and payment_qr_code !~ '[[:cntrl:]]')),
  payment_bank_bin text check (payment_bank_bin is null or payment_bank_bin ~ '^[0-9]{6}$'),
  payment_account_number text check (payment_account_number is null or payment_account_number ~ '^[0-9A-Za-z]{1,32}$'),
  payment_account_name text check (payment_account_name is null or (length(payment_account_name) between 1 and 128 and payment_account_name !~ '[[:cntrl:]]')),
  payment_description text check (payment_description is null or (length(payment_description) between 1 and 64 and payment_description !~ '[[:cntrl:]]')),
  created_at timestamptz not null default clock_timestamp(),
  paid_at timestamptz,
  unique (owner, idempotency_key),
  check ((payment_qr_code is null) = (payment_bank_bin is null)
    and (payment_qr_code is null) = (payment_account_number is null)
    and (payment_qr_code is null) = (payment_account_name is null)
    and (payment_qr_code is null) = (payment_description is null))
);
create unique index matrix_proton_topup_one_pending on atum_private.matrix_proton_topup_orders(owner)
  where status in ('creating', 'pending');
create index matrix_proton_topup_owner_history on atum_private.matrix_proton_topup_orders(owner, created_at desc);

alter table atum_private.matrix_proton_topup_packs enable row level security;
alter table atum_private.matrix_proton_topup_orders enable row level security;
revoke all on table atum_private.matrix_proton_topup_packs, atum_private.matrix_proton_topup_orders
  from public, anon, authenticated, service_role;

create function atum_private.matrix_proton_topup_order_json(v atum_private.matrix_proton_topup_orders)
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

create function atum_private.matrix_proton_topup_owner(p_owner uuid) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
end $$;

create function atum.matrix_proton_topup_catalog(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum_private.matrix_proton_topup_owner(p_owner);
  return jsonb_build_object('packs', coalesce((select jsonb_agg(jsonb_build_object(
    'id', p.id, 'amount_vnd', p.amount_vnd, 'paid_micro_protons', p.paid_micro_protons,
    'bonus_micro_protons', p.bonus_micro_protons, 'total_micro_protons', p.paid_micro_protons + p.bonus_micro_protons)
    order by p.amount_vnd) from atum_private.matrix_proton_topup_packs p where p.active), '[]'::jsonb),
    'checkout_open', coalesce((select checkout_open from ledger.settings where singleton), false));
end $$;

create function atum.matrix_proton_topup_create(
  p_owner uuid, p_pack_id text, p_idempotency_key uuid, p_checkout_origin text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_order atum_private.matrix_proton_topup_orders; v_pack atum_private.matrix_proton_topup_packs;
begin
  perform atum_private.matrix_proton_topup_owner(p_owner);
  if p_idempotency_key is null or p_pack_id is null or p_pack_id !~ '^[a-z0-9][a-z0-9-]{0,63}$'
    or p_checkout_origin is null or p_checkout_origin !~ '^https://[A-Za-z0-9.-]+(:[0-9]+)?$' then
    raise exception 'matrix_invalid';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('matrix-proton-topup:' || p_owner::text, 161));
  select * into v_order from atum_private.matrix_proton_topup_orders
    where owner = p_owner and idempotency_key = p_idempotency_key;
  if found then
    if v_order.pack_id <> p_pack_id then raise exception 'matrix_conflict'; end if;
    return atum_private.matrix_proton_topup_order_json(v_order);
  end if;
  if not coalesce((select checkout_open from ledger.settings where singleton), false) then
    raise exception 'matrix_checkout_unavailable';
  end if;
  select * into v_pack from atum_private.matrix_proton_topup_packs where id = p_pack_id and active;
  if not found then raise exception 'matrix_invalid'; end if;
  if exists (select 1 from atum_private.matrix_proton_topup_orders
      where owner = p_owner and status in ('creating', 'pending')) then
    raise exception 'matrix_order_pending';
  end if;
  insert into atum_private.matrix_proton_topup_orders
    (owner, idempotency_key, pack_id, amount_vnd, paid_micro_protons, bonus_micro_protons, checkout_origin)
  values (p_owner, p_idempotency_key, v_pack.id, v_pack.amount_vnd, v_pack.paid_micro_protons,
    v_pack.bonus_micro_protons, p_checkout_origin)
  returning * into v_order;
  return atum_private.matrix_proton_topup_order_json(v_order);
end $$;

create function atum.matrix_proton_topup_order(p_owner uuid, p_order_id uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_order atum_private.matrix_proton_topup_orders;
begin
  perform atum_private.matrix_proton_topup_owner(p_owner);
  select * into v_order from atum_private.matrix_proton_topup_orders where id = p_order_id and owner = p_owner;
  if not found then raise exception 'matrix_not_found'; end if;
  return atum_private.matrix_proton_topup_order_json(v_order);
end $$;

create function atum.matrix_proton_topup_for_provider(p_order_code bigint) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select atum_private.matrix_proton_topup_order_json(o)
  from atum_private.matrix_proton_topup_orders o where o.order_code = p_order_code;
$$;

create function atum.matrix_proton_topup_claim_creation(p_order_id uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_order atum_private.matrix_proton_topup_orders; v_claimed boolean := false;
begin
  select * into v_order from atum_private.matrix_proton_topup_orders where id = p_order_id for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if not v_order.creation_claimed and v_order.status = 'creating' then
    if not coalesce((select checkout_open from ledger.settings where singleton), false) then
      raise exception 'matrix_checkout_unavailable';
    end if;
    update atum_private.matrix_proton_topup_orders set creation_claimed = true,
      creation_expires_at = clock_timestamp() + interval '30 minutes' where id = p_order_id returning * into v_order;
    v_claimed := true;
  end if;
  return jsonb_build_object('claimed', v_claimed, 'order', atum_private.matrix_proton_topup_order_json(v_order)
    || jsonb_build_object('provider_id', v_order.provider_id, 'checkout_origin', v_order.checkout_origin,
      'creation_expires_at', v_order.creation_expires_at));
end $$;

create function atum.matrix_proton_topup_record_creation_rejection(p_order_id uuid, p_reason text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_order atum_private.matrix_proton_topup_orders;
begin
  if p_reason not in ('provider_unauthorized', 'provider_forbidden', 'deadline_elapsed_before_post') then
    raise exception 'matrix_invalid';
  end if;
  select * into v_order from atum_private.matrix_proton_topup_orders where id = p_order_id for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if v_order.status <> 'creating' or v_order.provider_id is not null then return atum_private.matrix_proton_topup_order_json(v_order); end if;
  if not v_order.creation_claimed or v_order.creation_expires_at is null then raise exception 'matrix_reconciliation_pending'; end if;
  if p_reason = 'deadline_elapsed_before_post' and v_order.creation_expires_at > clock_timestamp() then
    raise exception 'matrix_invalid';
  end if;
  update atum_private.matrix_proton_topup_orders set status = 'cancelled' where id = p_order_id returning * into v_order;
  return atum_private.matrix_proton_topup_order_json(v_order);
end $$;

create function atum.matrix_proton_topup_record_payment_details(
  p_order_id uuid, p_order_code bigint, p_amount_vnd bigint, p_qr_code text, p_bank_bin text,
  p_account_number text, p_account_name text, p_description text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_order atum_private.matrix_proton_topup_orders;
begin
  if p_qr_code is null or length(p_qr_code) not between 1 and 1024 or p_qr_code ~ '[[:cntrl:]]'
    or p_bank_bin !~ '^[0-9]{6}$' or p_account_number !~ '^[0-9A-Za-z]{1,32}$'
    or p_account_name is null or length(p_account_name) not between 1 and 128 or p_account_name ~ '[[:cntrl:]]'
    or p_description is null or length(p_description) not between 1 and 64 or p_description ~ '[[:cntrl:]]' then
    raise exception 'matrix_invalid';
  end if;
  select * into v_order from atum_private.matrix_proton_topup_orders where id = p_order_id for update;
  if not found or v_order.order_code <> p_order_code or v_order.amount_vnd <> p_amount_vnd then
    raise exception 'matrix_payment_mismatch';
  end if;
  if v_order.payment_qr_code is null and v_order.status in ('creating', 'pending') and v_order.creation_claimed then
    update atum_private.matrix_proton_topup_orders set payment_qr_code = p_qr_code, payment_bank_bin = p_bank_bin,
      payment_account_number = p_account_number, payment_account_name = p_account_name, payment_description = p_description
      where id = p_order_id returning * into v_order;
  end if;
  return atum_private.matrix_proton_topup_order_json(v_order);
end $$;

create function atum.matrix_proton_topup_record_payment(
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

revoke all on function atum_private.matrix_proton_topup_pack_guard(),
  atum_private.matrix_proton_topup_order_json(atum_private.matrix_proton_topup_orders),
  atum_private.matrix_proton_topup_owner(uuid) from public, anon, authenticated, service_role;
revoke all on function atum.matrix_proton_topup_catalog(uuid), atum.matrix_proton_topup_create(uuid, text, uuid, text),
  atum.matrix_proton_topup_order(uuid, uuid), atum.matrix_proton_topup_for_provider(bigint),
  atum.matrix_proton_topup_claim_creation(uuid), atum.matrix_proton_topup_record_creation_rejection(uuid, text),
  atum.matrix_proton_topup_record_payment_details(uuid, bigint, bigint, text, text, text, text, text),
  atum.matrix_proton_topup_record_payment(bigint, text, bigint, text, text)
  from public, anon, authenticated, service_role;
grant execute on function atum.matrix_proton_topup_catalog(uuid), atum.matrix_proton_topup_create(uuid, text, uuid, text),
  atum.matrix_proton_topup_order(uuid, uuid), atum.matrix_proton_topup_for_provider(bigint),
  atum.matrix_proton_topup_claim_creation(uuid), atum.matrix_proton_topup_record_creation_rejection(uuid, text),
  atum.matrix_proton_topup_record_payment_details(uuid, bigint, bigint, text, text, text, text, text),
  atum.matrix_proton_topup_record_payment(bigint, text, bigint, text, text)
  to service_role;
