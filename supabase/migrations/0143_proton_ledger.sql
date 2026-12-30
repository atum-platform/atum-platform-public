-- Proton ledger v1, Atum layer (spec/proton-ledger/v1) over the vendored
-- pgledger core in 0142. Amounts are bigint micro-Protons. Accounts belong to
-- principals, never auth.users. Every write is idempotent by caller key; every
-- operation locks all accounts it touches up front, in id order, so concurrent
-- operations cannot deadlock or overspend.

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'ledger_service') then
    create role ledger_service nologin;
  end if;
end $$;

create table ledger.settings (
  singleton boolean primary key default true check (singleton),
  commission_bps integer not null check (commission_bps between 0 and 10000),
  updated_at timestamptz not null default now()
);
-- Owner decision 2026-09-26: Atum keeps 30 percent, the creator 70 percent.
insert into ledger.settings (commission_bps) values (3000);

create table ledger.system_accounts (
  name text primary key check (name in ('topup', 'promo', 'commission', 'usage')),
  account text not null unique references ledger.pgledger_accounts (id)
);
-- Sources may only go negative; revenue may only go positive.
insert into ledger.system_accounts (name, account) values
  ('topup', (select id from ledger.pgledger_create_account('system:topup', 'PROTON_MICRO', true, false))),
  ('promo', (select id from ledger.pgledger_create_account('system:promo', 'PROTON_MICRO', true, false))),
  ('commission', (select id from ledger.pgledger_create_account('system:commission', 'PROTON_MICRO', false, true))),
  ('usage', (select id from ledger.pgledger_create_account('system:usage', 'PROTON_MICRO', false, true)));

create table ledger.principal_accounts (
  principal uuid primary key references atum.principals (id),
  paid text not null unique references ledger.pgledger_accounts (id),
  earned text not null unique references ledger.pgledger_accounts (id),
  promo text not null unique references ledger.pgledger_accounts (id),
  held_paid text not null unique references ledger.pgledger_accounts (id),
  held_earned text not null unique references ledger.pgledger_accounts (id),
  held_promo text not null unique references ledger.pgledger_accounts (id),
  created_at timestamptz not null default now()
);

create table ledger.operations (
  id uuid primary key,
  kind text not null check (kind in
    ('topup', 'grant_promo', 'hold', 'settle_usage', 'settle_purchase', 'release', 'reverse')),
  idempotency_key text not null check (length(idempotency_key) between 1 and 200),
  fingerprint text not null,
  principal uuid references atum.principals (id),
  reference text,
  result jsonb not null,
  created_at timestamptz not null default now(),
  unique (kind, idempotency_key)
);
-- One credit per payment order, one settlement per marketplace order, one
-- reversal per operation, whatever idempotency keys callers use.
create unique index operations_topup_reference on ledger.operations (reference) where kind = 'topup';
create unique index operations_purchase_order on ledger.operations (reference) where kind = 'settle_purchase';
create unique index operations_reversed_once on ledger.operations (reference) where kind = 'reverse';
create index operations_principal_time on ledger.operations (principal, created_at desc);

create table ledger.holds (
  id uuid primary key,
  principal uuid not null references atum.principals (id),
  purpose text not null check (purpose in ('usage', 'purchase')),
  amount bigint not null check (amount > 0),
  from_promo bigint not null check (from_promo >= 0),
  from_earned bigint not null check (from_earned >= 0),
  from_paid bigint not null check (from_paid >= 0),
  state text not null default 'open' check (state in ('open', 'settled', 'released')),
  charged bigint check (charged >= 0 and charged <= amount),
  opened_by uuid not null references ledger.operations (id),
  closed_by uuid references ledger.operations (id),
  created_at timestamptz not null default now(),
  closed_at timestamptz,
  check (from_promo + from_earned + from_paid = amount),
  check ((state = 'open') = (closed_by is null)),
  check ((state = 'settled') = (charged is not null))
);
create index holds_open on ledger.holds (principal, created_at) where state = 'open';

create index pgledger_transfers_operation on ledger.pgledger_transfers ((metadata ->> 'operation'));

-- ---- internal helpers (no API role may call these) ----

create function ledger._fail(p_code text) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  raise exception '%', p_code using errcode = 'P0001';
end $$;

create function ledger._fingerprint(p_args jsonb) returns text
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select encode(sha256(convert_to(p_args::text, 'UTF8')), 'hex')
$$;

create function ledger._system(p_name text) returns text
language sql stable set search_path = pg_catalog, pg_temp as $$
  select account from ledger.system_accounts where name = p_name
$$;

create function ledger._ids(a ledger.principal_accounts) returns text[]
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select array[a.paid, a.earned, a.promo, a.held_paid, a.held_earned, a.held_promo]
$$;

create function ledger._lock(p_ids text[]) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  perform 1 from ledger.pgledger_accounts where id = any (p_ids) order by id for update;
end $$;

create function ledger._tr(p_from text, p_to text, p_amount bigint) returns ledger.transfer_request
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select case when p_amount > 0 then row(p_from, p_to, p_amount::numeric)::ledger.transfer_request end
$$;

create function ledger._move(p_op uuid, p_kind text, p_reference text, p_requests ledger.transfer_request[])
returns void language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  requests ledger.transfer_request[] := array_remove(p_requests, null);
begin
  if coalesce(cardinality(requests), 0) = 0 then return; end if;
  perform ledger.pgledger_create_transfers(
    transfer_requests => requests,
    event_at => null::timestamptz,
    metadata => jsonb_build_object('operation', p_op, 'kind', p_kind, 'reference', p_reference));
exception when raise_exception then
  if sqlerrm like '%does not allow negative balance%' then
    perform ledger._fail('ledger_insufficient_protons');
  end if;
  raise;
end $$;

create function ledger._accounts(p_principal uuid) returns ledger.principal_accounts
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  a ledger.principal_accounts;
  prefix text := 'principal:' || p_principal::text || ':';
begin
  if p_principal is null or not exists (
    select 1 from atum.principals where id = p_principal and kind = 'human' and state = 'active'
  ) then
    perform ledger._fail('ledger_unknown_principal');
  end if;
  select * into a from ledger.principal_accounts where principal = p_principal;
  if found then return a; end if;
  perform pg_advisory_xact_lock(hashtextextended('ledger.accounts:' || p_principal::text, 0));
  select * into a from ledger.principal_accounts where principal = p_principal;
  if found then return a; end if;
  insert into ledger.principal_accounts (principal, paid, earned, promo, held_paid, held_earned, held_promo)
  values (p_principal,
    (select id from ledger.pgledger_create_account(prefix || 'paid', 'PROTON_MICRO', false, true)),
    (select id from ledger.pgledger_create_account(prefix || 'earned', 'PROTON_MICRO', false, true)),
    (select id from ledger.pgledger_create_account(prefix || 'promo', 'PROTON_MICRO', false, true)),
    (select id from ledger.pgledger_create_account(prefix || 'held_paid', 'PROTON_MICRO', false, true)),
    (select id from ledger.pgledger_create_account(prefix || 'held_earned', 'PROTON_MICRO', false, true)),
    (select id from ledger.pgledger_create_account(prefix || 'held_promo', 'PROTON_MICRO', false, true)))
  returning * into a;
  return a;
end $$;

-- Existing accounts of any principal state: settling or releasing a hold must
-- still work after an owner is suspended.
create function ledger._existing(p_principal uuid) returns ledger.principal_accounts
language sql stable set search_path = pg_catalog, pg_temp as $$
  select * from ledger.principal_accounts where principal = p_principal
$$;

create function ledger._balances(p_principal uuid) returns jsonb
language sql stable set search_path = pg_catalog, pg_temp as $$
  with a as (select * from ledger.principal_accounts where principal = p_principal),
  b as (
    select
      coalesce((select balance from ledger.pgledger_accounts where id = a.paid), 0)::bigint as paid,
      coalesce((select balance from ledger.pgledger_accounts where id = a.earned), 0)::bigint as earned,
      coalesce((select balance from ledger.pgledger_accounts where id = a.promo), 0)::bigint as promo,
      coalesce((select sum(balance) from ledger.pgledger_accounts
        where id in (a.held_paid, a.held_earned, a.held_promo)), 0)::bigint as held
    from a
  )
  select coalesce(
    (select jsonb_build_object('paid', paid, 'earned', earned, 'promo', promo, 'held', held,
      'available', paid + earned + promo) from b),
    jsonb_build_object('paid', 0, 'earned', 0, 'promo', 0, 'held', 0, 'available', 0))
$$;

-- Serializes one (kind, key) and returns the stored result of a replay.
create function ledger._replay(p_kind text, p_key text, p_fingerprint text) returns jsonb
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  o ledger.operations;
begin
  if p_key is null or length(p_key) not between 1 and 200 then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  perform pg_advisory_xact_lock(hashtextextended('ledger.op:' || p_kind || ':' || p_key, 0));
  select * into o from ledger.operations where kind = p_kind and idempotency_key = p_key;
  if not found then return null; end if;
  if o.fingerprint <> p_fingerprint then perform ledger._fail('ledger_idempotency_conflict'); end if;
  return o.result;
end $$;

create function ledger._record(p_op uuid, p_kind text, p_key text, p_fingerprint text,
  p_principal uuid, p_reference text, p_result jsonb) returns jsonb
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  insert into ledger.operations (id, kind, idempotency_key, fingerprint, principal, reference, result)
  values (p_op, p_kind, p_key, p_fingerprint, p_principal, p_reference, p_result);
  return p_result;
end $$;

create function ledger._open_hold(p_hold uuid, p_purpose text) returns ledger.holds
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  h ledger.holds;
begin
  if p_hold is null then perform ledger._fail('ledger_invalid_argument'); end if;
  select * into h from ledger.holds where id = p_hold for update;
  if not found then perform ledger._fail('ledger_hold_not_found'); end if;
  if h.state <> 'open' then perform ledger._fail('ledger_hold_not_open'); end if;
  if p_purpose is not null and h.purpose <> p_purpose then perform ledger._fail('ledger_invalid_argument'); end if;
  return h;
end $$;

-- Returns everything of an open hold to its buckets and closes it.
create function ledger._release(h ledger.holds, p_op uuid, p_key text, p_fingerprint text) returns jsonb
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  a ledger.principal_accounts := ledger._existing(h.principal);
  r jsonb;
begin
  perform ledger._lock(ledger._ids(a));
  perform ledger._move(p_op, 'release', h.id::text, array[
    ledger._tr(a.held_promo, a.promo, h.from_promo),
    ledger._tr(a.held_earned, a.earned, h.from_earned),
    ledger._tr(a.held_paid, a.paid, h.from_paid)]);
  r := jsonb_build_object('operation', p_op, 'kind', 'release', 'hold', h.id, 'principal', h.principal,
    'released', h.amount, 'balances', ledger._balances(h.principal));
  perform ledger._record(p_op, 'release', p_key, p_fingerprint, h.principal, h.id::text, r);
  update ledger.holds set state = 'released', closed_by = p_op, closed_at = now() where id = h.id;
  return r;
end $$;

-- ---- API ----

create function ledger.topup(p_principal uuid, p_amount bigint, p_reference text, p_key text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  fp text := ledger._fingerprint(jsonb_build_array('topup', p_principal, p_amount, p_reference));
  op uuid := gen_random_uuid();
  a ledger.principal_accounts;
  r jsonb;
begin
  if p_amount is null or p_amount <= 0 or p_reference is null or length(p_reference) not between 1 and 200 then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  r := ledger._replay('topup', p_key, fp);
  if r is not null then return r; end if;
  a := ledger._accounts(p_principal);
  perform pg_advisory_xact_lock(hashtextextended('ledger.topup:' || p_reference, 0));
  if exists (select 1 from ledger.operations where kind = 'topup' and reference = p_reference) then
    perform ledger._fail('ledger_duplicate_reference');
  end if;
  perform ledger._lock(array[ledger._system('topup'), a.paid]);
  perform ledger._move(op, 'topup', p_reference, array[ledger._tr(ledger._system('topup'), a.paid, p_amount)]);
  r := jsonb_build_object('operation', op, 'kind', 'topup', 'principal', p_principal, 'amount', p_amount,
    'reference', p_reference, 'balances', ledger._balances(p_principal));
  return ledger._record(op, 'topup', p_key, fp, p_principal, p_reference, r);
end $$;

create function ledger.grant_promo(p_principal uuid, p_amount bigint, p_reason text, p_key text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  fp text := ledger._fingerprint(jsonb_build_array('grant_promo', p_principal, p_amount, p_reason));
  op uuid := gen_random_uuid();
  a ledger.principal_accounts;
  r jsonb;
begin
  if p_amount is null or p_amount <= 0 or p_reason is null or length(p_reason) not between 1 and 200 then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  r := ledger._replay('grant_promo', p_key, fp);
  if r is not null then return r; end if;
  a := ledger._accounts(p_principal);
  perform ledger._lock(array[ledger._system('promo'), a.promo]);
  perform ledger._move(op, 'grant_promo', p_reason, array[ledger._tr(ledger._system('promo'), a.promo, p_amount)]);
  r := jsonb_build_object('operation', op, 'kind', 'grant_promo', 'principal', p_principal, 'amount', p_amount,
    'reason', p_reason, 'balances', ledger._balances(p_principal));
  return ledger._record(op, 'grant_promo', p_key, fp, p_principal, p_reason, r);
end $$;

create function ledger.hold(p_principal uuid, p_amount bigint, p_purpose text, p_key text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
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
  a := ledger._accounts(p_principal);
  perform ledger._lock(ledger._ids(a));
  select balance into b_promo from ledger.pgledger_accounts where id = a.promo;
  select balance into b_earned from ledger.pgledger_accounts where id = a.earned;
  select balance into b_paid from ledger.pgledger_accounts where id = a.paid;
  if b_promo + b_earned + b_paid < p_amount then perform ledger._fail('ledger_insufficient_protons'); end if;
  -- Spend order: promo, then earned, then paid.
  f_promo := least(p_amount, b_promo);
  rest := p_amount - f_promo;
  f_earned := least(rest, b_earned);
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

create function ledger.settle_usage(p_hold uuid, p_amount bigint, p_key text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  fp text := ledger._fingerprint(jsonb_build_array('settle_usage', p_hold, p_amount));
  op uuid := gen_random_uuid();
  h ledger.holds;
  a ledger.principal_accounts;
  usage text := ledger._system('usage');
  r jsonb;
  c_promo bigint; c_earned bigint; c_paid bigint;
begin
  if p_amount is null or p_amount < 0 then perform ledger._fail('ledger_invalid_argument'); end if;
  r := ledger._replay('settle_usage', p_key, fp);
  if r is not null then return r; end if;
  h := ledger._open_hold(p_hold, 'usage');
  if p_amount > h.amount then perform ledger._fail('ledger_invalid_argument'); end if;
  a := ledger._existing(h.principal);
  perform ledger._lock(ledger._ids(a) || usage);
  -- Charge in spend order; the rest returns to the bucket it came from.
  c_promo := least(p_amount, h.from_promo);
  c_earned := least(p_amount - c_promo, h.from_earned);
  c_paid := p_amount - c_promo - c_earned;
  perform ledger._move(op, 'settle_usage', h.id::text, array[
    ledger._tr(a.held_promo, usage, c_promo),
    ledger._tr(a.held_earned, usage, c_earned),
    ledger._tr(a.held_paid, usage, c_paid),
    ledger._tr(a.held_promo, a.promo, h.from_promo - c_promo),
    ledger._tr(a.held_earned, a.earned, h.from_earned - c_earned),
    ledger._tr(a.held_paid, a.paid, h.from_paid - c_paid)]);
  r := jsonb_build_object('operation', op, 'kind', 'settle_usage', 'hold', h.id, 'principal', h.principal,
    'charged', p_amount, 'released', h.amount - p_amount,
    'charged_breakdown', jsonb_build_object('promo', c_promo, 'earned', c_earned, 'paid', c_paid),
    'balances', ledger._balances(h.principal));
  perform ledger._record(op, 'settle_usage', p_key, fp, h.principal, h.id::text, r);
  update ledger.holds set state = 'settled', charged = p_amount, closed_by = op, closed_at = now() where id = h.id;
  return r;
end $$;

create function ledger.settle_purchase(p_hold uuid, p_seller uuid, p_order text, p_key text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  fp text := ledger._fingerprint(jsonb_build_array('settle_purchase', p_hold, p_seller, p_order));
  op uuid := gen_random_uuid();
  h ledger.holds;
  a ledger.principal_accounts;
  s ledger.principal_accounts;
  commission text := ledger._system('commission');
  bps integer;
  r jsonb;
  s_promo bigint; s_earned bigint; s_paid bigint;
begin
  if p_order is null or length(p_order) not between 1 and 200 then perform ledger._fail('ledger_invalid_argument'); end if;
  r := ledger._replay('settle_purchase', p_key, fp);
  if r is not null then return r; end if;
  h := ledger._open_hold(p_hold, 'purchase');
  if p_seller = h.principal then perform ledger._fail('ledger_self_purchase'); end if;
  s := ledger._accounts(p_seller);
  perform pg_advisory_xact_lock(hashtextextended('ledger.order:' || p_order, 0));
  if exists (select 1 from ledger.operations where kind = 'settle_purchase' and reference = p_order) then
    perform ledger._fail('ledger_duplicate_reference');
  end if;
  a := ledger._existing(h.principal);
  perform ledger._lock(ledger._ids(a) || ledger._ids(s) || commission);
  select commission_bps into bps from ledger.settings;
  -- The seller's share of each bucket rounds down; commission takes the rest.
  s_promo := h.from_promo * (10000 - bps) / 10000;
  s_earned := h.from_earned * (10000 - bps) / 10000;
  s_paid := h.from_paid * (10000 - bps) / 10000;
  perform ledger._move(op, 'settle_purchase', p_order, array[
    ledger._tr(a.held_promo, s.promo, s_promo),
    ledger._tr(a.held_promo, commission, h.from_promo - s_promo),
    ledger._tr(a.held_earned, s.earned, s_earned),
    ledger._tr(a.held_earned, commission, h.from_earned - s_earned),
    ledger._tr(a.held_paid, s.earned, s_paid),
    ledger._tr(a.held_paid, commission, h.from_paid - s_paid)]);
  r := jsonb_build_object('operation', op, 'kind', 'settle_purchase', 'hold', h.id, 'principal', h.principal,
    'order', p_order, 'seller', p_seller, 'amount', h.amount, 'commission_bps', bps,
    'seller_share', s_promo + s_earned + s_paid,
    'commission', h.amount - s_promo - s_earned - s_paid,
    'seller_breakdown', jsonb_build_object('earned', s_earned + s_paid, 'promo', s_promo),
    'balances', ledger._balances(h.principal));
  perform ledger._record(op, 'settle_purchase', p_key, fp, h.principal, p_order, r);
  update ledger.holds set state = 'settled', charged = h.amount, closed_by = op, closed_at = now() where id = h.id;
  return r;
end $$;

create function ledger.release(p_hold uuid, p_key text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  fp text := ledger._fingerprint(jsonb_build_array('release', p_hold));
  r jsonb;
begin
  r := ledger._replay('release', p_key, fp);
  if r is not null then return r; end if;
  return ledger._release(ledger._open_hold(p_hold, null), gen_random_uuid(), p_key, fp);
end $$;

-- Releases holds a crashed caller never closed. Run on a schedule.
create function ledger.release_stale_holds(p_older_than interval, p_limit integer)
returns integer language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  h ledger.holds;
  n integer := 0;
begin
  if p_older_than is null or p_older_than < interval '5 minutes' then perform ledger._fail('ledger_invalid_argument'); end if;
  for h in
    select * from ledger.holds
    where state = 'open' and created_at < now() - p_older_than
    order by created_at limit least(greatest(coalesce(p_limit, 100), 1), 1000)
    for update skip locked
  loop
    perform ledger._release(h, gen_random_uuid(), 'stale:' || h.id::text,
      ledger._fingerprint(jsonb_build_array('release', h.id)));
    n := n + 1;
  end loop;
  return n;
end $$;

-- Usage holds nobody closed: a restart, a crash, or a settlement that kept failing.
-- They are charged the full amount the person reserved, so Atum never pays for an
-- abandoned call. Purchase holds are never touched here: whether their order stands
-- decides them. One hold per call, so each call is one short transaction that locks
-- one principal's accounts: a batch would hold several principals' locks at once
-- and could deadlock with settle_purchase. A hold that cannot settle (its principal
-- was suspended, say) is skipped, never blocking the ones behind it. The caller
-- loops until this returns null.
create function ledger.settle_stale_usage_hold(p_older_than interval)
returns uuid language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  h ledger.holds;
begin
  if p_older_than is null or p_older_than < interval '5 minutes' then perform ledger._fail('ledger_invalid_argument'); end if;
  for h in
    select * from ledger.holds
    where state = 'open' and purpose = 'usage' and created_at < now() - p_older_than
    order by created_at limit 20
    for update skip locked
  loop
    begin
      perform ledger.settle_usage(h.id, h.amount, 'stale-settle:' || h.id::text);
      return h.id;
    exception when others then
      continue;  -- its subtransaction rolled back, releasing that principal's locks
    end;
  end loop;
  return null;
end $$;

create function ledger.reverse(p_operation uuid, p_reason text, p_actor text, p_key text)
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

create function ledger.balances(p_principal uuid)
returns jsonb language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_principal is null or not exists (select 1 from atum.principals where id = p_principal and kind = 'human') then
    perform ledger._fail('ledger_unknown_principal');
  end if;
  return ledger._balances(p_principal);
end $$;

create function ledger.statement(p_principal uuid, p_limit integer, p_before timestamptz)
returns table (at timestamptz, operation uuid, kind text, bucket text, amount bigint, reference text)
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select e.created_at,
    (t.metadata ->> 'operation')::uuid,
    t.metadata ->> 'kind',
    case e.account_id
      when a.paid then 'paid' when a.earned then 'earned' when a.promo then 'promo'
      when a.held_paid then 'held_paid' when a.held_earned then 'held_earned' when a.held_promo then 'held_promo'
    end,
    e.amount::bigint,
    t.metadata ->> 'reference'
  from ledger.principal_accounts a
  join ledger.pgledger_entries e on e.account_id in (a.paid, a.earned, a.promo, a.held_paid, a.held_earned, a.held_promo)
  join ledger.pgledger_transfers t on t.id = e.transfer_id
  where a.principal = p_principal and (p_before is null or e.created_at < p_before)
  order by e.created_at desc, e.id desc
  limit least(greatest(coalesce(p_limit, 50), 1), 500)
$$;

create function ledger.check_invariants()
returns table (check_name text, ok boolean, detail text)
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select 'balanced', s = 0, 'sum=' || s
  from (select coalesce(sum(balance), 0) as s from ledger.pgledger_accounts where currency = 'PROTON_MICRO') x
  union all
  select 'no_negative_user_balances', n = 0, 'accounts=' || n
  from (select count(*) as n from ledger.principal_accounts pa
        join ledger.pgledger_accounts acc on acc.id = any (ledger._ids(pa)) where acc.balance < 0) x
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

-- ---- privileges ----

revoke all on all tables in schema ledger from public;
revoke all on all functions in schema ledger from public;
do $$
declare
  api_role text;
begin
  foreach api_role in array array['anon', 'authenticated', 'service_role', 'ledger_service'] loop
    if exists (select 1 from pg_roles where rolname = api_role) then
      execute format('revoke all on all tables in schema ledger from %I', api_role);
      execute format('revoke all on all functions in schema ledger from %I', api_role);
      execute format('revoke all on schema ledger from %I', api_role);
    end if;
  end loop;
end $$;
-- Read-only role for monitoring: it can run the invariant check and nothing else.
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'ledger_monitor') then
    create role ledger_monitor nologin;
  end if;
end $$;
grant usage on schema ledger to service_role, ledger_service, ledger_monitor;
-- Only the platform issues Protons (payment webhook, promotions), reverses, or
-- releases stale holds (which could refund a purchase whose order stands).
-- Services spend through holds; a compromised service cannot mint or refund.
grant execute on function
  ledger.topup(uuid, bigint, text, text),
  ledger.grant_promo(uuid, bigint, text, text),
  ledger.reverse(uuid, text, text, text),
  ledger.release_stale_holds(interval, integer)
to service_role;
grant execute on function
  ledger.hold(uuid, bigint, text, text),
  ledger.settle_usage(uuid, bigint, text),
  ledger.settle_purchase(uuid, uuid, text, text),
  ledger.release(uuid, text),
  ledger.settle_stale_usage_hold(interval),
  ledger.balances(uuid),
  ledger.statement(uuid, integer, timestamptz),
  ledger.check_invariants()
to service_role, ledger_service;
grant execute on function ledger.check_invariants() to ledger_monitor;
-- A per-schema default cannot revoke PostgreSQL's global EXECUTE-for-PUBLIC default,
-- so the explicit revokes above plus the "nothing executable by PUBLIC" tests guard
-- functions added later.
