-- Atum Store purchases: atomic wallet debit + entitlement under the caller's
-- wallet row lock (plan decision 4). No client-writable column, no client
-- price; the purchase request carries only the offer identity, the confirmed
-- offer_version, and an idempotency key. Ownership is the entitlement row.
-- Plan of record: atum-app:docs/plans/2026-09-10-atum-store.md (decisions 2-4, 10).
-- Fix round FX-P (review 2026-09-11), in place: purchase reactivates a revoked
-- entitlement against the new purchase (B7); paid debits respect
-- spending_enabled; the entitlements projection carries catalog_owned across
-- every item state for the v2 envelope (B5); refunds serialize on the
-- purchase row lock so refund-once holds for free purchases too.

create table atum_private.catalog_purchases (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id),
  idempotency_key uuid not null,
  offer_id uuid not null,
  offer_version integer not null,
  kind text not null,
  item_id text not null,
  amount_protons bigint not null check (amount_protons >= 0),
  status text not null default 'completed' check (status in ('completed','refunded')),
  created_at timestamptz not null default now(),
  refunded_at timestamptz,
  refund_reason text check (refund_reason is null
    or pg_catalog.length(pg_catalog.btrim(refund_reason)) between 8 and 1000),
  unique (user_id, idempotency_key),
  foreign key (offer_id, offer_version) references atum_private.catalog_offer_versions(offer_id, version),
  foreign key (kind, item_id) references atum_private.catalog_items(kind, id)
);

create table atum_private.catalog_entitlements (
  user_id uuid not null references auth.users(id),
  kind text not null,
  item_id text not null,
  purchase_id uuid not null references atum_private.catalog_purchases(id),
  state text not null default 'active' check (state in ('active','revoked')),
  granted_at timestamptz not null default now(),
  revoked_at timestamptz,
  primary key (user_id, kind, item_id),
  foreign key (kind, item_id) references atum_private.catalog_items(kind, id)
);

-- One debit per purchase, never rewritten. Free (price 0) acquisitions write
-- no ledger rows at all, like the metered path writes no hold for zero cost.
create table atum_private.proton_catalog_debits (
  purchase_id uuid primary key references atum_private.catalog_purchases(id),
  user_id uuid not null references auth.users(id),
  amount_protons bigint not null check (amount_protons >= 0),
  created_at timestamptz not null default now()
);
create trigger proton_catalog_debits_append_only before update or delete
  on atum_private.proton_catalog_debits
  for each row execute function atum.guard_action_append_only();

-- At most one refund per debit, and only ever for the debit's exact account
-- and amount: a refund can return a real debit once, never mint a credit.
create table atum_private.proton_catalog_refunds (
  purchase_id uuid primary key references atum_private.proton_catalog_debits(purchase_id),
  user_id uuid not null references auth.users(id),
  amount_protons bigint not null check (amount_protons >= 0),
  reason text not null check (pg_catalog.length(pg_catalog.btrim(reason)) between 8 and 1000),
  created_at timestamptz not null default now()
);
create trigger proton_catalog_refunds_append_only before update or delete
  on atum_private.proton_catalog_refunds
  for each row execute function atum.guard_action_append_only();

create function atum_private.guard_catalog_refund_matches_debit()
returns trigger language plpgsql set search_path = '' as $$
declare debit atum_private.proton_catalog_debits%rowtype;
begin
  select * into debit from atum_private.proton_catalog_debits d
    where d.purchase_id = new.purchase_id;
  if debit.purchase_id is null or debit.user_id <> new.user_id
    or debit.amount_protons <> new.amount_protons then
    raise exception 'refund_debit_mismatch' using errcode = '22023';
  end if;
  return new;
end;
$$;
create trigger proton_catalog_refunds_matches_debit before insert
  on atum_private.proton_catalog_refunds
  for each row execute function atum_private.guard_catalog_refund_matches_debit();

alter table atum_private.catalog_purchases enable row level security;
alter table atum_private.catalog_entitlements enable row level security;
alter table atum_private.proton_catalog_debits enable row level security;
alter table atum_private.proton_catalog_refunds enable row level security;
revoke all on atum_private.catalog_purchases, atum_private.catalog_entitlements,
  atum_private.proton_catalog_debits, atum_private.proton_catalog_refunds
  from public, anon, authenticated, service_role;
revoke all on function atum_private.guard_catalog_refund_matches_debit()
  from public, anon, authenticated, service_role;

create function atum_private.catalog_purchase_projection(row_value atum_private.catalog_purchases)
returns jsonb language sql stable set search_path = '' as $$
  select pg_catalog.jsonb_build_object('id',row_value.id,'offer_id',row_value.offer_id,
    'offer_version',row_value.offer_version,'kind',row_value.kind,'item_id',row_value.item_id,
    'amount_protons',row_value.amount_protons,'status',row_value.status,
    'created_at',row_value.created_at,'refunded_at',row_value.refunded_at);
$$;
create function atum_private.catalog_entitlement_projection(row_value atum_private.catalog_entitlements)
returns jsonb language sql stable set search_path = '' as $$
  select pg_catalog.jsonb_build_object('kind',row_value.kind,'id',row_value.item_id,
    'state',row_value.state,'granted_at',row_value.granted_at,'revoked_at',row_value.revoked_at,
    'purchase_id',row_value.purchase_id);
$$;
revoke all on function atum_private.catalog_purchase_projection(atum_private.catalog_purchases),
  atum_private.catalog_entitlement_projection(atum_private.catalog_entitlements)
  from public, anon, authenticated, service_role;

-- One statement snapshot: a price and a balance are never from different moments.
create function atum.desktop_store_catalog(target_user_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare result jsonb;
begin
  perform atum_private.ensure_proton_wallet(target_user_id);
  select pg_catalog.jsonb_build_object(
    'items', coalesce((
      select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'kind',i.kind,'id',i.id,'title',i.title,'summary',i.summary,'detail',i.detail,
        'glyph',i.glyph,'accent',i.accent,'source',i.source,
        'featured',i.featured,'sort_order',i.sort_order,
        'offer',case when o.id is null then null else pg_catalog.jsonb_build_object(
          'id',o.id,'version',o.version,'price_protons',o.price_protons) end,
        'hashes',coalesce((
          select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
            'sha256',h.sha256,'hermes_release',h.hermes_release))
          from atum_private.catalog_item_hashes h
          where h.kind = i.kind and h.item_id = i.id), '[]'::jsonb)
      ) order by i.sort_order, i.id)
      from atum_private.catalog_items i
      left join atum_private.catalog_offers o
        on o.kind = i.kind and o.item_id = i.id and o.active
      where i.state = 'listed'), '[]'::jsonb),
    'entitlements', coalesce((
      select pg_catalog.jsonb_agg(atum_private.catalog_entitlement_projection(e) order by e.granted_at)
      from atum_private.catalog_entitlements e
      where e.user_id = target_user_id), '[]'::jsonb),
    'available_protons', greatest(0,
      coalesce(w.balance_protons,0) - atum_private.proton_held(target_user_id)))
  into result
  from (select 1) as one_row
  left join atum_private.proton_wallets w on w.user_id = target_user_id;
  return result;
end;
$$;

-- Decision 4, atomically. The caller's wallet row lock is the per-account
-- serialization for free and paid acquisitions alike; the entitlement primary
-- key is the ownership invariant and is checked inside that lock, before any
-- debit. The confirmed offer_version is a non-authoritative concurrency token:
-- a mismatch returns offer_changed with the active offer and charges nothing.
create function atum.desktop_purchase_catalog_item(
  target_user_id uuid, target_offer_id uuid, target_offer_version integer, target_idempotency_key uuid
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  wallet atum_private.proton_wallets%rowtype;
  existing atum_private.catalog_purchases%rowtype;
  offer atum_private.catalog_offers%rowtype;
  entitlement atum_private.catalog_entitlements%rowtype;
  purchase atum_private.catalog_purchases%rowtype;
  available numeric;
begin
  if target_offer_id is null or target_offer_version is null or target_idempotency_key is null then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  perform atum_private.ensure_proton_wallet(target_user_id);
  insert into atum_private.proton_wallets(user_id) values(target_user_id) on conflict do nothing;
  select * into wallet from atum_private.proton_wallets where user_id = target_user_id for update;

  select * into existing from atum_private.catalog_purchases p
    where p.user_id = target_user_id and p.idempotency_key = target_idempotency_key;
  if existing.id is not null then
    if existing.offer_id <> target_offer_id then
      raise exception 'idempotency_conflict' using errcode = '22023';
    end if;
    select * into entitlement from atum_private.catalog_entitlements e
      where e.purchase_id = existing.id;
    return pg_catalog.jsonb_build_object(
      'outcome',case when existing.status = 'refunded' then 'refunded' else 'completed' end,
      'purchase',atum_private.catalog_purchase_projection(existing),
      'entitlement',case when entitlement.purchase_id is null then null
        else atum_private.catalog_entitlement_projection(entitlement) end);
  end if;

  select * into offer from atum_private.catalog_offers o where o.id = target_offer_id;
  if offer.id is null or not offer.active or offer.item_id is null or not exists(
    select 1 from atum_private.catalog_items i
    where i.kind = offer.kind and i.id = offer.item_id and i.state = 'listed') then
    raise exception 'offer_unavailable' using errcode = '22023';
  end if;
  if offer.version <> target_offer_version then
    return pg_catalog.jsonb_build_object('outcome','offer_changed',
      'offer',pg_catalog.jsonb_build_object('id',offer.id,'version',offer.version,
        'price_protons',offer.price_protons));
  end if;
  select * into entitlement from atum_private.catalog_entitlements e
    where e.user_id = target_user_id and e.kind = offer.kind and e.item_id = offer.item_id
      and e.state = 'active';
  if entitlement.purchase_id is not null then
    return pg_catalog.jsonb_build_object('outcome','already_owned',
      'entitlement',atum_private.catalog_entitlement_projection(entitlement),
      'purchase',null);
  end if;
  -- The commercial switch gates paid debits only; free acquisitions always
  -- work (review finding: catalog debits ignored spending_enabled).
  if offer.price_protons > 0 and not coalesce((
    select s.spending_enabled from atum_private.proton_commercial_settings s where s.singleton
  ), false) then
    raise exception 'feature_unavailable' using errcode = '55000';
  end if;
  available := greatest(0, wallet.balance_protons - atum_private.proton_held(target_user_id));
  if offer.price_protons > available then
    raise exception 'insufficient_protons' using errcode = '22023';
  end if;

  insert into atum_private.catalog_purchases(
    user_id,idempotency_key,offer_id,offer_version,kind,item_id,amount_protons)
  values(target_user_id,target_idempotency_key,offer.id,offer.version,
    offer.kind,offer.item_id,offer.price_protons)
  returning * into purchase;
  if offer.price_protons > 0 then
    insert into atum_private.proton_catalog_debits(purchase_id,user_id,amount_protons)
      values(purchase.id,target_user_id,offer.price_protons);
    update atum_private.proton_wallets w set balance_protons = w.balance_protons - offer.price_protons
      where w.user_id = target_user_id;
  end if;
  -- A refunded item can be bought again (review B7): the only entitlement row
  -- that can conflict here is revoked — an active one returned already_owned
  -- above, all of it under the wallet lock — so reactivate it against the new
  -- purchase instead of dying on the ownership primary key.
  insert into atum_private.catalog_entitlements(user_id,kind,item_id,purchase_id,state)
    values(target_user_id,offer.kind,offer.item_id,purchase.id,'active')
    on conflict (user_id,kind,item_id) do update set
      purchase_id = excluded.purchase_id, state = 'active',
      granted_at = pg_catalog.now(), revoked_at = null
    returning * into entitlement;
  return pg_catalog.jsonb_build_object('outcome','completed',
    'purchase',atum_private.catalog_purchase_projection(purchase),
    'entitlement',atum_private.catalog_entitlement_projection(entitlement),
    'wallet',pg_catalog.jsonb_build_object('available_protons',greatest(0,
      wallet.balance_protons - offer.price_protons - atum_private.proton_held(target_user_id))));
end;
$$;

-- The projection the entitlements route signs (plan decision 7, envelope v2).
-- The database returns rows; the route adds v, issued_at, expires_at, key_id
-- and the signature. catalog_owned lists every catalog item in EVERY state —
-- listed, delisted and draft — because paid-ness must never depend on listing
-- (plan decision 10; review B5). Each entry carries the install identifier the
-- gateway matches on (0120 atum_private.catalog_item_identifier) and every
-- claimed hash, so the refund case is correct by construction: the item stays
-- catalog-owned, only the entitlement state changes.
create function atum.desktop_catalog_entitlements(target_user_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not atum.public_managed_subject_eligible(target_user_id) then
    raise exception 'denied' using errcode = '42501';
  end if;
  return pg_catalog.jsonb_build_object('account_id',target_user_id,
    'entitlements',coalesce((
      select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'kind',e.kind,'id',e.item_id,'state',e.state,'granted_at',e.granted_at)
        order by e.granted_at)
      from atum_private.catalog_entitlements e
      where e.user_id = target_user_id), '[]'::jsonb),
    'catalog_owned',coalesce((
      select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'kind',i.kind,'id',i.id,
        'identifier',atum_private.catalog_item_identifier(i.kind,i.id,i.source),
        'hashes',coalesce((
          select pg_catalog.jsonb_agg(h.sha256 order by h.sha256)
          from atum_private.catalog_item_hashes h
          where h.kind = i.kind and h.item_id = i.id), '[]'::jsonb))
        order by i.kind, i.id)
      from atum_private.catalog_items i), '[]'::jsonb));
end;
$$;

-- Service/admin only: a compensating refund entry, wallet credit, purchase ->
-- refunded, entitlement -> revoked, once (W5.12). Free purchases have no
-- ledger rows, so a refund there revokes ownership without moving Protons.
-- The purchase row lock is the refund-once serialization for paid and free
-- purchases alike: a free purchase has no refund row to conflict on, so
-- without it two concurrent refunds both passed the stale status check
-- (review finding).
create function atum.refund_catalog_purchase(target_purchase_id uuid, reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  purchase atum_private.catalog_purchases%rowtype;
  debit atum_private.proton_catalog_debits%rowtype;
begin
  if reason is null or pg_catalog.char_length(pg_catalog.btrim(reason)) not between 8 and 1000 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  select * into purchase from atum_private.catalog_purchases p
    where p.id = target_purchase_id for update;
  if purchase.id is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  perform 1 from atum_private.proton_wallets w where w.user_id = purchase.user_id for update;
  if purchase.status = 'refunded' or exists(
    select 1 from atum_private.proton_catalog_refunds r where r.purchase_id = purchase.id) then
    raise exception 'already_refunded' using errcode = '22023';
  end if;
  select * into debit from atum_private.proton_catalog_debits d where d.purchase_id = purchase.id;
  if debit.purchase_id is not null then
    insert into atum_private.proton_catalog_refunds(purchase_id,user_id,amount_protons,reason)
      values(purchase.id,debit.user_id,debit.amount_protons,pg_catalog.btrim(reason));
    update atum_private.proton_wallets w set balance_protons = w.balance_protons + debit.amount_protons
      where w.user_id = debit.user_id;
  end if;
  update atum_private.catalog_purchases p
    set status = 'refunded', refunded_at = pg_catalog.now(), refund_reason = pg_catalog.btrim(reason)
    where p.id = purchase.id;
  update atum_private.catalog_entitlements e set state = 'revoked', revoked_at = pg_catalog.now()
    where e.purchase_id = purchase.id;
  return pg_catalog.jsonb_build_object('purchase_id',purchase.id,'user_id',purchase.user_id,
    'amount_protons',coalesce(debit.amount_protons,0),'status','refunded');
end;
$$;

revoke all on function atum.desktop_store_catalog(uuid),
  atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid),
  atum.desktop_catalog_entitlements(uuid), atum.refund_catalog_purchase(uuid,text)
  from public, anon, authenticated;
grant execute on function atum.desktop_store_catalog(uuid),
  atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid),
  atum.desktop_catalog_entitlements(uuid), atum.refund_catalog_purchase(uuid,text)
  to service_role;
