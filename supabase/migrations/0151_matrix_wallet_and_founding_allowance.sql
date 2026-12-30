-- The new app's Protons on the ledger (public launch G2-01·CM, stream CM).
--
-- Plan: atum-app docs/plans/2026-09-29-public-launch.md (G2-01·CM); the consumer's
-- contract proposal is G2-00c (atum-app feat/launch-ui,
-- docs/plans/2026-09-28-launch-ui-protons-contract.md) and CM's answer is
-- docs/reviews/2026-09-29-cm-g2-00c-provider-response.md. Ledger contract:
-- spec/proton-ledger/v1 (0142, 0143).
--
-- 1. The founding allowance (owner decision O13, 2026-09-28): 50,000 Protons for each of
--    the first 100 accounts, then the standard 10,000, into the ledger's promo bucket; at
--    most 25 grants a day. A person past the day's limit keeps a deferred claim: its kind
--    was fixed when they first asked, and a later sign-in grants it. 0144 gave every
--    person 10,000 with a ceiling of 200 a day; those grants are recorded below as granted
--    standard claims and do not take founding places.
--    G4-19 hardens the claim without a rewrite: one claim per verified email or Google
--    subject (a unique identity key on the claim), bots excluded (a claim that is never
--    granted), and "default model only" enforced by the promo provenance at reservation.
-- 2. The MAS principal's wallet and activity reads, for GET /api/matrix/v1/wallet and
--    GET /api/matrix/v1/wallet/history. The composition files are DA's; this migration
--    supplies the functions and apps/shell/src/lib/matrix-wallet.ts the module.
--
-- Changes: adds ledger.allowance_policy, ledger.allowance_claims (and its guard
-- ledger._guard_allowance_claim), ledger.settings.checkout_open and the index
-- ledger.holds_principal_time; replaces atum.matrix_starter_grant(uuid) (0144); adds
-- atum.matrix_wallet(uuid) and atum.matrix_wallet_history(uuid,integer,timestamptz,uuid).
-- No ledger money function (topup, grant_promo, hold, settle, release, reverse) changes.
--
-- Every function names pg_temp last (0142 explains why an empty search_path is not
-- enough) and starts closed to PUBLIC.

-- Checkout for new-app accounts is G2-02·CM. Until an operator opens it, the wallet says
-- it is closed and the app never offers to buy.
alter table ledger.settings add column checkout_open boolean not null default false;

create table ledger.allowance_policy (
  singleton boolean primary key default true check (singleton),
  founding_amount bigint not null check (founding_amount > 0),
  founding_slots integer not null check (founding_slots >= 0),
  standard_amount bigint not null check (standard_amount > 0),
  daily_limit integer not null check (daily_limit >= 0),
  updated_at timestamptz not null default now()
);
-- Amounts in micro-Protons (spec/proton-ledger/v1 "Units").
insert into ledger.allowance_policy (founding_amount, founding_slots, standard_amount, daily_limit)
values (50000 * 1000000::bigint, 100, 10000 * 1000000::bigint, 25);

-- One claim per principal. seq is the order people first asked under this migration: it
-- decides founding places, whatever day the grant itself lands. Claims recorded from
-- 0144's grants (the backfill below, and the adoption in matrix_starter_grant) are
-- standard, so their seq never competes for a founding place.
create table ledger.allowance_claims (
  principal uuid primary key references atum.principals (id),
  seq bigint generated always as identity unique,
  kind text not null check (kind in ('founding', 'standard')),
  amount bigint not null check (amount > 0),
  state text not null default 'deferred' check (state in ('deferred', 'granted')),
  claimed_at timestamptz not null default now(),
  granted_at timestamptz,
  operation uuid unique references ledger.operations (id),
  check ((state = 'granted') = (operation is not null)),
  check ((state = 'granted') = (granted_at is not null))
);
create index allowance_claims_granted on ledger.allowance_claims (granted_at) where state = 'granted';
create index allowance_claims_founding on ledger.allowance_claims (seq) where kind = 'founding';

-- A claim only ever moves deferred -> granted, keeping its place, kind and amount. It is
-- never deleted: the founding places are counted from these rows.
create function ledger._guard_allowance_claim() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if tg_op = 'DELETE' or old.state <> 'deferred' or new.state <> 'granted'
    or (new.principal, new.seq, new.kind, new.amount, new.claimed_at)
       is distinct from (old.principal, old.seq, old.kind, old.amount, old.claimed_at) then
    raise exception 'ledger_allowance_claim_immutable' using errcode = 'P0001';
  end if;
  return new;
end $$;
create trigger allowance_claims_guard before update or delete on ledger.allowance_claims
  for each row execute function ledger._guard_allowance_claim();

-- 0144's grants, recorded as what they were: 10,000 Protons, standard, granted. The lock
-- is the one 0144's function takes before a new grant, so none lands while this reads;
-- one already waiting on it is adopted by the new function below.
select pg_advisory_xact_lock(hashtextextended('atum.matrix_starter_grant', 0));
insert into ledger.allowance_claims (principal, kind, amount, state, claimed_at, granted_at, operation)
select o.principal, 'standard', (o.result ->> 'amount')::bigint, 'granted', o.created_at, o.created_at, o.id
from ledger.operations o
where o.kind = 'grant_promo' and o.idempotency_key like 'starter:%' and o.principal is not null
order by o.created_at, o.principal;

-- The activity read lists a person's holds newest first.
create index holds_principal_time on ledger.holds (principal, created_at desc, id desc);

-- The founding allowance, once per person (O13). The ledger key 'starter:<principal>' is
-- 0144's, so a grant can never be issued twice whatever happens to the claim rows.
create or replace function atum.matrix_starter_grant(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  claim ledger.allowance_claims;
  policy ledger.allowance_policy;
  earlier ledger.operations;
  founding_taken integer;
  granted_today integer;
  r jsonb;
begin
  -- One serialization point for founding places and the daily limit (0144's lock).
  perform pg_advisory_xact_lock(hashtextextended('atum.matrix_starter_grant', 0));
  select * into claim from ledger.allowance_claims where principal = p_owner;
  if claim.principal is not null and claim.state = 'granted' then
    return jsonb_build_object('state', 'granted', 'kind', claim.kind, 'amount', claim.amount);
  end if;
  select * into strict policy from ledger.allowance_policy;
  if claim.principal is null then
    perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
    if not found then raise exception 'matrix_denied'; end if;
    -- A 0144 grant that was waiting on the lock while 0151 applied: record it as it was.
    select * into earlier from ledger.operations
      where kind = 'grant_promo' and idempotency_key = 'starter:' || p_owner::text;
    if earlier.id is not null then
      insert into ledger.allowance_claims (principal, kind, amount, state, claimed_at, granted_at, operation)
      values (p_owner, 'standard', (earlier.result ->> 'amount')::bigint, 'granted', earlier.created_at,
        earlier.created_at, earlier.id)
      returning * into claim;
      return jsonb_build_object('state', 'granted', 'kind', claim.kind, 'amount', claim.amount);
    end if;
    select count(*) into founding_taken from (
      select 1 from ledger.allowance_claims where kind = 'founding' limit policy.founding_slots) f;
    insert into ledger.allowance_claims (principal, kind, amount)
    values (p_owner,
      case when founding_taken < policy.founding_slots then 'founding' else 'standard' end,
      case when founding_taken < policy.founding_slots then policy.founding_amount else policy.standard_amount end)
    returning * into claim;
  end if;
  -- "A day" is a calendar day in Vietnam, where Atum launches.
  select count(*) into granted_today from (
    select 1 from ledger.allowance_claims
    where state = 'granted'
      and granted_at >= (date_trunc('day', now() at time zone 'Asia/Ho_Chi_Minh') at time zone 'Asia/Ho_Chi_Minh')
    limit policy.daily_limit) t;
  if granted_today >= policy.daily_limit then
    -- The claim stays, with its place and kind; a later sign-in grants it.
    return jsonb_build_object('state', 'deferred', 'kind', claim.kind, 'amount', claim.amount);
  end if;
  -- The reason is what the ledger shows: 'founding', or 0144's 'starter' for the standard
  -- allowance, so a standard grant replays identically under 0144's function too.
  r := ledger.grant_promo(p_owner, claim.amount, case claim.kind when 'founding' then 'founding' else 'starter' end,
    'starter:' || p_owner::text);
  update ledger.allowance_claims
    set state = 'granted', granted_at = now(), operation = (r ->> 'operation')::uuid
    where principal = p_owner;
  return jsonb_build_object('state', 'granted', 'kind', claim.kind, 'amount', claim.amount);
end $$;

-- GET /api/matrix/v1/wallet: what the person can spend now, in micro-Protons, their
-- allowance and whether buying is open. The caller passes the principal it has already
-- authenticated (the MAS token, resolved by atum.matrix_resolve_principal); the client
-- never names one.
create function atum.matrix_wallet(p_owner uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  claim ledger.allowance_claims;
begin
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  select * into claim from ledger.allowance_claims where principal = p_owner;
  return jsonb_build_object(
    'unit', 'micro_proton',
    'balances', ledger._balances(p_owner),
    'allowance', case when claim.principal is null then null else jsonb_build_object(
      'kind', claim.kind, 'state', claim.state, 'amount', claim.amount, 'granted_at', claim.granted_at) end,
    'checkout_open', coalesce((select s.checkout_open from ledger.settings s), false));
end $$;

-- GET /api/matrix/v1/wallet/history: the person's activity, newest first, one row per
-- event rather than per ledger entry:
--   usage, purchase  one row per hold: pending while open (the reservation), charged
--                    once settled (what was charged), released when nothing was;
--   topup, grant     money in (reference: the payment order, or the grant's reason);
--   sale             a buyer's purchase reaching this person as its seller;
--   reversal         an operator's correction, signed as it moved this person's money.
-- Amounts are signed micro-Protons as they changed what the person can spend. Pages
-- continue strictly before (p_before_at, p_before_id), both or neither.
create function atum.matrix_wallet_history(p_owner uuid, p_limit integer, p_before_at timestamptz, p_before_id uuid)
returns jsonb language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  a ledger.principal_accounts;
  result jsonb;
begin
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  if p_limit is null or p_limit not between 1 and 101 or (p_before_at is null) <> (p_before_id is null) then
    raise exception 'matrix_invalid';
  end if;
  select * into a from ledger.principal_accounts where principal = p_owner;
  if not found then return '[]'::jsonb; end if;
  with holds as (
    select h.id, h.created_at as at, h.purpose as kind,
      case h.state when 'open' then 'pending' when 'settled' then 'charged' else 'released' end as status,
      case h.state when 'open' then -h.amount when 'settled' then -h.charged else 0 end as amount,
      case when h.purpose = 'purchase' and h.state = 'settled' then c.reference end as reference,
      h.closed_at
    from ledger.holds h
    left join ledger.operations c on c.id = h.closed_by
    where h.principal = p_owner
      and (p_before_at is null or (h.created_at, h.id) < (p_before_at, p_before_id))
  ), moved as (
    -- Only the available buckets: a buyer's settlement leaves from a holding bucket and
    -- is already its hold's row.
    select (t.metadata ->> 'operation')::uuid as id, max(e.created_at) as at,
      case t.metadata ->> 'kind' when 'topup' then 'topup' when 'grant_promo' then 'grant'
        when 'settle_purchase' then 'sale' else 'reversal' end as kind,
      'completed' as status, sum(e.amount)::bigint as amount,
      max(t.metadata ->> 'reference') as reference, null::timestamptz as closed_at
    from ledger.pgledger_entries e
    join ledger.pgledger_transfers t on t.id = e.transfer_id
    where e.account_id in (a.paid, a.earned, a.promo)
      and t.metadata ->> 'kind' in ('topup', 'grant_promo', 'settle_purchase', 'reverse')
    group by t.metadata ->> 'operation', t.metadata ->> 'kind'
  ), activity as (
    select * from holds
    union all
    select * from moved where p_before_at is null or (at, id) < (p_before_at, p_before_id)
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'at', x.at, 'kind', x.kind, 'status', x.status,
      'amount', x.amount, 'reference', x.reference, 'closed_at', x.closed_at) order by x.at desc, x.id desc), '[]'::jsonb)
    into result
  from (select * from activity order by at desc, id desc limit p_limit) x;
  return result;
end $$;

revoke all on table ledger.allowance_policy, ledger.allowance_claims from public;
revoke all on function ledger._guard_allowance_claim() from public;
revoke all on function atum.matrix_wallet(uuid), atum.matrix_wallet_history(uuid, integer, timestamptz, uuid)
  from public, anon, authenticated;
do $$
declare
  api_role text;
begin
  foreach api_role in array array['anon', 'authenticated', 'service_role', 'ledger_service', 'ledger_monitor'] loop
    if exists (select 1 from pg_roles where rolname = api_role) then
      execute format('revoke all on table ledger.allowance_policy, ledger.allowance_claims from %I', api_role);
      execute format('revoke all on function ledger._guard_allowance_claim() from %I', api_role);
    end if;
  end loop;
end $$;
-- create or replace keeps 0144's grants on matrix_starter_grant (service_role only).
grant execute on function atum.matrix_wallet(uuid), atum.matrix_wallet_history(uuid, integer, timestamptz, uuid)
  to service_role;
