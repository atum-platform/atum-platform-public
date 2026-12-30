-- 0393: at-cost usage billing on the Proton ledger (COST-PT slice P1,
-- contract atum.usage-billing/1, spec/usage-billing/v1).
--
-- Owner rulings 2026-11-01/02: a user pays, at cost (markup 10,000 bps), only
-- for what they directly use; AI inference keeps its 1.5x gateway price and is
-- untouched here. This migration adds no meter and moves no money by itself:
--   * ledger.usage_rates: versioned, append-only, forward-only at-cost rates.
--     Seeded: agent-home storage, Drive storage and invite email. Cloud compute
--     (P3, after reading the deployed taskSlots) and embeddings (P2/0262)
--     publish their own revisions; cloud_computer is reserved with no unit.
--   * ledger.usage_lines: append-only record of what each usage cost, who paid,
--     the promo/earned/paid split, any shortfall, and the ledger operation.
--   * ledger.charge (0314) gains kinds usage_storage/usage_email, which may debit
--     a company wallet. agent_hire/agent_hire_renewal are byte-for-byte the same
--     path (active human accounts only).
--   * ledger.charge_usage: the direct usage charge P4 will call per payer and
--     day. It derives the rate and price, charges what is available in the
--     ledger's spend order (promo, earned, paid), never overdraws, and records
--     the rest as a shortfall that Atum absorbs. P6 reads the shortfall to mark
--     the payer suspended.
--
-- The held 0190 is not required. A later UNMODIFIED 0190 would drop every kind
-- added after it (0314's and these); it stays held, as the 0322 runbook says.
-- Rollback: supabase/rollbacks/0393_usage_billing.down.sql (refused once any
-- usage line or usage operation exists).
begin;
set local lock_timeout = '10s';

do $preflight$
begin
  if to_regclass('ledger.usage_rates') is not null or to_regclass('ledger.usage_lines') is not null
    or to_regclass('atum_private.usage_billing_predecessors') is not null
    or to_regprocedure('ledger.charge_usage(uuid,text,text,text,bigint,timestamptz,timestamptz,text,text)') is not null
    or to_regprocedure('ledger._reverse_pre_0393(uuid,text,text,text)') is not null then
    raise exception '0393 apply refused: already applied or partial state';
  end if;
  if to_regprocedure('ledger.charge(uuid,bigint,text,text,text)') is null
    or to_regprocedure('ledger._existing(uuid)') is null
    or to_regprocedure('atum_private.proton_charge(bigint,integer,integer)') is null
    or to_regclass('atum_private.company_workspaces') is null
    or to_regclass('atum_private.proton_commercial_settings') is null then
    raise exception '0393 refused: apply the ledger charge (0314), metered pricing (0109) and company workspaces first';
  end if;
  if md5((select prosrc from pg_proc where oid = 'ledger.charge(uuid,bigint,text,text,text)'::regprocedure))
      <> '1129f27bc4b419c10cee34801b2a75d0' then
    raise exception '0393 refused: ledger.charge is not 0314''s reviewed body';
  end if;
  -- 0143's reversal (production, 0190 held) or 0190's (full replay); both refuse usage kinds.
  if to_regprocedure('ledger.reverse(uuid,text,text,text)') is null
    or md5((select prosrc from pg_proc where oid = 'ledger.reverse(uuid,text,text,text)'::regprocedure))
      not in ('a34c167615984faaf0768e349c8d2e4e', 'd3f2c57fee64eaa681d875a71f4ed249') then
    raise exception '0393 refused: ledger.reverse is not a reviewed 0143/0190 body';
  end if;
  if (select usd_vnd_rate from atum_private.proton_commercial_settings where singleton) is null then
    raise exception '0393 refused: the commercial USD/VND rate is missing';
  end if;
end $preflight$;

-- ── Predecessors (for the exact rollback) ─────────────────────────────────────
create table atum_private.usage_billing_predecessors (
  object_name text primary key check (object_name in (
    'ledger.operations.operations_kind_check', 'ledger.charge(uuid,bigint,text,text,text)',
    'ledger.reverse(uuid,text,text,text)')),
  definition text not null,
  acl aclitem[]
);
alter table atum_private.usage_billing_predecessors enable row level security;
revoke all on table atum_private.usage_billing_predecessors from public, anon, authenticated, service_role;

-- ── Ledger kinds ──────────────────────────────────────────────────────────────
do $$
declare v_definition text; v_kinds text[];
begin
  select pg_get_constraintdef(oid) into v_definition from pg_constraint
    where conname = 'operations_kind_check' and conrelid = 'ledger.operations'::regclass;
  if v_definition is null then raise exception '0393 refused: ledger.operations kinds are missing'; end if;
  -- The parallel company member-fund lane (0392) may already have appended its one
  -- kind; it is accepted and kept. 0393 restores exactly what it captured.
  select array_agg(m[1] order by m[1]) into v_kinds
    from regexp_matches(v_definition, '''([a-z_]+)''::text', 'g') m
    where m[1] <> 'company_member_transfer';
  -- Production (0190 held) and a full replay (0190 applied) are the two reviewed sets.
  if v_kinds <> array['agent_hire','agent_hire_renewal','cloud_admission_settle','cloud_trial_grant',
      'grant_promo','hold','release','reverse','settle_purchase','settle_usage','topup']::text[]
     and v_kinds <> array['agent_hire','agent_hire_renewal','claw_back','cloud_admission_settle',
      'cloud_trial_grant','grant_promo','hold','release','reverse','settle_purchase','settle_usage','topup']::text[] then
    raise exception '0393 refused: ledger.operations kinds are not a reviewed post-0314 set';
  end if;
  insert into atum_private.usage_billing_predecessors (object_name, definition)
    values ('ledger.operations.operations_kind_check', v_definition);
  alter table ledger.operations drop constraint operations_kind_check;
  execute 'alter table ledger.operations add constraint operations_kind_check '
    || regexp_replace(v_definition, '\]\)\)\)$', ', ''usage_storage''::text, ''usage_email''::text])))');
end $$;

insert into atum_private.usage_billing_predecessors (object_name, definition)
  values ('ledger.charge(uuid,bigint,text,text,text)',
    pg_get_functiondef('ledger.charge(uuid,bigint,text,text,text)'::regprocedure));

-- ── Rates ─────────────────────────────────────────────────────────────────────
-- price = floor(quantity * supplier_micro_usd * usd_vnd_rate * markup_bps / (per_units * 10000))
-- micro-Protons: proton_charge (0109) of the same micro-USD, rounded down.
create table ledger.usage_rates (
  revision text primary key check (revision ~ '^[a-z_]+@[0-9]{8}[.][0-9]{1,3}$'),
  category text not null check (category in
    ('cloud_compute', 'agent_home_storage', 'drive_storage', 'embeddings', 'invite_email', 'cloud_computer')),
  unit text not null,
  supplier_micro_usd bigint not null check (supplier_micro_usd > 0),
  per_units bigint not null check (per_units > 0),
  usd_vnd_rate integer not null check (usd_vnd_rate between 1 and 1000000),
  markup_bps integer not null check (markup_bps = 10000),
  effective_from timestamptz not null,
  basis text not null check (length(basis) between 1 and 400),
  created_at timestamptz not null default clock_timestamp(),
  unique (category, effective_from),
  check (split_part(revision, '@', 1) = category),
  -- cloud_computer is reserved: no unit is defined, so no revision can exist yet.
  check ((category, unit) in (('cloud_compute', 'slot_second'), ('agent_home_storage', 'byte_hour'),
    ('drive_storage', 'byte_hour'), ('embeddings', 'token'), ('invite_email', 'message')))
);

-- AWS storage units: GB = 2^30 bytes, month = 730 hours; 2^30 * 730 = 783,831,531,520 byte-hours.
insert into ledger.usage_rates
  (revision, category, unit, supplier_micro_usd, per_units, usd_vnd_rate, markup_bps, effective_from, basis)
select r.revision, r.category, r.unit, r.supplier, r.per_units, s.usd_vnd_rate, 10000,
  '2026-11-02T00:00:00+07:00'::timestamptz, r.basis
from atum_private.proton_commercial_settings s
cross join (values
  ('agent_home_storage@20261102.1', 'agent_home_storage', 'byte_hour', 25000::bigint, 783831531520::bigint,
    'S3 Standard ap-southeast-1 $0.025 per GB-month (2026-11-01 snapshot)'),
  ('drive_storage@20261102.1', 'drive_storage', 'byte_hour', 176000::bigint, 783831531520::bigint,
    'Drive per used GB-month: gp3 $0.096 + daily snapshots ~$0.05 + nightly S3 archive ~$0.03 (infra/aws/drive/README.md)'),
  ('invite_email@20261102.1', 'invite_email', 'message', 100::bigint, 1::bigint,
    'SES $0.10 per 1,000 messages')
) as r(revision, category, unit, supplier, per_units, basis)
where s.singleton;

-- Publication and recording are serialized per category. A publisher holds the
-- exclusive category lock from its insert until it commits; every usage writer takes
-- the shared lock before it selects a rate and holds it until it commits. So a
-- recording either commits before the new revision exists (and the publisher then
-- sees its line) or waits and prices with the committed revision. A revision that
-- would re-price a usage already recorded at or after its start is refused.
create function ledger._usage_rate_lock(p_category text, p_exclusive boolean) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if p_exclusive then
    perform pg_advisory_xact_lock(hashtextextended('ledger.usage_rate:' || p_category, 0));
  else
    perform pg_advisory_xact_lock_shared(hashtextextended('ledger.usage_rate:' || p_category, 0));
  end if;
end $$;

create function atum_private.usage_rate_guard() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if tg_op <> 'INSERT' then raise exception 'usage_rate_immutable' using errcode = 'P0001'; end if;
  perform ledger._usage_rate_lock(new.category, true);
  -- Rates only ever change going forward, checked under the publication lock.
  if new.effective_from <= clock_timestamp() then
    raise exception 'usage_rate_not_forward' using errcode = 'P0001';
  end if;
  if exists (select 1 from ledger.usage_lines where category = new.category and usage_start >= new.effective_from) then
    raise exception 'usage_rate_would_reprice' using errcode = 'P0001';
  end if;
  return new;
end $$;
create trigger usage_rate_guard before insert or update or delete on ledger.usage_rates
  for each row execute function atum_private.usage_rate_guard();
create trigger usage_rate_no_truncate before truncate on ledger.usage_rates
  for each statement execute function atum_private.usage_rate_guard();

-- The revision in effect at a usage's start.
create function ledger._usage_rate_at(p_category text, p_at timestamptz) returns ledger.usage_rates
language sql stable set search_path = pg_catalog, pg_temp as $$
  select * from ledger.usage_rates where category = p_category and effective_from <= p_at
  order by effective_from desc limit 1
$$;

-- Every contract amount is a JSON safe integer (<= 2^53 - 1); a larger price is refused.
create function ledger._usage_price(p_quantity bigint, r ledger.usage_rates) returns bigint
language plpgsql immutable set search_path = pg_catalog, pg_temp as $$
declare v_price numeric := div(p_quantity::numeric * r.supplier_micro_usd * r.usd_vnd_rate * r.markup_bps,
  r.per_units::numeric * 10000);
begin
  if v_price > 9007199254740991 then perform ledger._fail('usage_amount_out_of_range'); end if;
  return v_price::bigint;
end $$;

-- ── Usage lines ───────────────────────────────────────────────────────────────
create table ledger.usage_lines (
  id uuid primary key default gen_random_uuid(),
  idempotency_key text not null unique check (idempotency_key ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,159}$'),
  fingerprint text not null,
  payer uuid not null references atum.principals (id),
  payer_kind text not null check (payer_kind in ('personal', 'company')),
  category text not null,
  unit text not null,
  quantity bigint not null check (quantity between 1 and 9007199254740991),
  usage_start timestamptz not null,
  usage_end timestamptz not null,
  source_reference text not null check (source_reference ~ '^[a-z_]+:[A-Za-z0-9._:-]{1,160}$'),
  rate_revision text not null references ledger.usage_rates (revision),
  funding text not null check (funding in ('wallet', 'trial', 'included')),
  cost_micro_protons bigint not null check (cost_micro_protons between 1 and 9007199254740991),
  charged_micro_protons bigint not null check (charged_micro_protons >= 0),
  covered_micro_protons bigint not null check (covered_micro_protons >= 0),
  shortfall_micro_protons bigint not null check (shortfall_micro_protons >= 0),
  promo_micro_protons bigint not null check (promo_micro_protons >= 0),
  earned_micro_protons bigint not null check (earned_micro_protons >= 0),
  paid_micro_protons bigint not null check (paid_micro_protons >= 0),
  operation uuid unique references ledger.operations (id),
  created_at timestamptz not null default clock_timestamp(),
  check (usage_end > usage_start),
  check (cost_micro_protons = charged_micro_protons + covered_micro_protons + shortfall_micro_protons),
  check (charged_micro_protons = promo_micro_protons + earned_micro_protons + paid_micro_protons),
  check ((operation is null) = (charged_micro_protons = 0)),
  check ((funding = 'wallet') = (covered_micro_protons = 0)),
  check (funding = 'wallet' or (charged_micro_protons = 0 and shortfall_micro_protons = 0))
);
create index usage_lines_payer_time on ledger.usage_lines (payer, created_at desc);
create index usage_lines_category_start on ledger.usage_lines (category, usage_start);
-- P6 seam: a payer with an unpaid shortfall is the suspension candidate.
create index usage_lines_shortfall on ledger.usage_lines (payer, created_at) where shortfall_micro_protons > 0;

-- Every writer (this migration's charge, P3's compute lines) goes through the same
-- checks: the payer kind matches the principal, the unit is the rate's, the rate is
-- the one in effect at the usage start, and the price is the rate's price.
create function atum_private.usage_line_guard() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare v_kind text; r ledger.usage_rates;
begin
  if tg_op <> 'INSERT' then raise exception 'usage_line_immutable' using errcode = 'P0001'; end if;
  perform ledger._usage_rate_lock(new.category, false);
  select kind into v_kind from atum.principals where id = new.payer;
  if (new.payer_kind = 'personal' and v_kind is distinct from 'human')
     or (new.payer_kind = 'company' and (v_kind is distinct from 'organization'
       or not exists (select 1 from atum_private.company_workspaces where principal = new.payer))) then
    raise exception 'usage_payer_mismatch' using errcode = 'P0001';
  end if;
  r := ledger._usage_rate_at(new.category, new.usage_start);
  if r.revision is distinct from new.rate_revision or r.unit <> new.unit
     or ledger._usage_price(new.quantity, r) <> new.cost_micro_protons then
    raise exception 'usage_rate_mismatch' using errcode = 'P0001';
  end if;
  return new;
end $$;
create trigger usage_line_guard before insert or update or delete on ledger.usage_lines
  for each row execute function atum_private.usage_line_guard();
create trigger usage_line_no_truncate before truncate on ledger.usage_lines
  for each statement execute function atum_private.usage_line_guard();

create function ledger._usage_time(p_at timestamptz) returns text
language sql stable set search_path = pg_catalog, pg_temp as $$
  select to_char(p_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
$$;

-- The atum.usage-billing/1 `usage.line` projection.
create function ledger._usage_line_json(l ledger.usage_lines) returns jsonb
language sql stable set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('v', 1, 'lineId', l.id, 'idempotencyKey', l.idempotency_key,
    'payerKind', l.payer_kind, 'payer', l.payer, 'category', l.category, 'unit', l.unit,
    'quantity', l.quantity, 'usageStart', ledger._usage_time(l.usage_start),
    'usageEnd', ledger._usage_time(l.usage_end), 'sourceReference', l.source_reference,
    'rateRevision', l.rate_revision, 'funding', l.funding,
    'state', case when l.funding <> 'wallet' then 'covered' when l.shortfall_micro_protons = 0 then 'charged'
      when l.charged_micro_protons = 0 then 'unfunded' else 'partial' end,
    'costMicroProtons', l.cost_micro_protons, 'chargedMicroProtons', l.charged_micro_protons,
    'coveredMicroProtons', l.covered_micro_protons, 'shortfallMicroProtons', l.shortfall_micro_protons,
    'split', jsonb_build_object('promo', l.promo_micro_protons, 'earned', l.earned_micro_protons,
      'paid', l.paid_micro_protons),
    'operation', l.operation,
    'reversal', (select o.id from ledger.operations o where o.kind = 'reverse' and o.reference = l.operation::text),
    'recordedAt', ledger._usage_time(l.created_at))
$$;

-- ── Direct charge: two usage kinds, company principals allowed ────────────────
-- Usage may debit a person (any state: usage they caused is still owed) or a
-- company workspace, from accounts that already exist; it never creates them.
-- Hire kinds keep 0314's exact path: an active human, accounts created on demand.
create function ledger._usage_accounts(p_principal uuid) returns ledger.principal_accounts
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
begin
  if p_principal is null or not exists (
    select 1 from atum.principals p where p.id = p_principal
      and (p.kind = 'human' or (p.kind = 'organization'
        and exists (select 1 from atum_private.company_workspaces c where c.principal = p.id)))
  ) then
    perform ledger._fail('ledger_unknown_principal');
  end if;
  return ledger._existing(p_principal);
end $$;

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
  c_promo := least(p_amount, b_promo);
  rest := p_amount - c_promo;
  c_earned := least(rest, b_earned);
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
revoke all on function ledger.charge(uuid, bigint, text, text, text) from public, anon, authenticated;
grant execute on function ledger.charge(uuid, bigint, text, text, text) to service_role;

-- ── Usage charge (the P4 meter's call) ────────────────────────────────────────
-- Returns atum.usage-billing/1 `usage.record.result`. The caller names who used
-- what; the ledger alone prices it. Same key + same record = same line; same key
-- + anything else = ledger_idempotency_conflict. Never overdraws.
create function ledger.charge_usage(p_payer uuid, p_payer_kind text, p_category text, p_unit text,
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

-- ── Reversal of a usage charge ────────────────────────────────────────────────
-- 0143/0190's ledger.reverse refuses the usage kinds. Its exact body is kept under
-- ledger._reverse_pre_0393 (rename keeps the bytes) and the new ledger.reverse
-- delegates every other operation to it unchanged. A usage charge is reversed by
-- inverting its own transfers, so each bucket (promo, earned, paid) gets back exactly
-- what it gave, once: a second reversal is refused, as for every other kind. The
-- usage line stays as recorded and names the reversal in its projection.
insert into atum_private.usage_billing_predecessors (object_name, definition, acl)
  select 'ledger.reverse(uuid,text,text,text)', pg_get_functiondef(oid), proacl
  from pg_proc where oid = 'ledger.reverse(uuid,text,text,text)'::regprocedure;
alter function ledger.reverse(uuid, text, text, text) rename to _reverse_pre_0393;
revoke all on function ledger._reverse_pre_0393(uuid, text, text, text) from public, anon, authenticated, service_role;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'ledger_service') then
    revoke all on function ledger._reverse_pre_0393(uuid, text, text, text) from ledger_service;
  end if;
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
  select * into o from ledger.operations where id = p_operation;
  if not found or o.kind not in ('usage_storage', 'usage_email') then
    return ledger._reverse_pre_0393(p_operation, p_reason, p_actor, p_key);
  end if;
  r := ledger._replay('reverse', p_key, fp);
  if r is not null then return r; end if;
  perform pg_advisory_xact_lock(hashtextextended('ledger.reverse:' || p_operation::text, 0));
  if exists (select 1 from ledger.operations where kind in ('reverse', 'claw_back') and reference = p_operation::text) then
    perform ledger._fail('ledger_not_reversible');
  end if;
  -- A usage charge moved the payer's promo/earned/paid to system:usage; send each back.
  select coalesce(array_agg(row(t.to_account_id, t.from_account_id, t.amount)::ledger.transfer_request), '{}'),
         coalesce(array_agg(t.to_account_id) || array_agg(t.from_account_id), '{}'),
         coalesce(sum(t.amount), 0)::bigint
    into requests, touched, total
  from ledger.pgledger_transfers t where t.metadata ->> 'operation' = p_operation::text;
  perform ledger._lock(touched);
  perform ledger._move(op, 'reverse', p_operation::text, requests);
  r := jsonb_build_object('operation', op, 'kind', 'reverse', 'reversed_operation', p_operation,
    'reversed_kind', o.kind, 'principal', o.principal, 'amount', total, 'reason', p_reason, 'actor', p_actor,
    'balances', ledger._balances(o.principal));
  return ledger._record(op, 'reverse', p_key, fp, o.principal, p_operation::text, r);
end $$;
-- The wrapper gets exactly the predecessor's callers (service_role; with 0190 also its operator role).
revoke all on function ledger.reverse(uuid, text, text, text) from public;
do $$
declare v_grantee text;
begin
  for v_grantee in select coalesce(r.rolname, 'public') from atum_private.usage_billing_predecessors p,
      aclexplode(p.acl) x left join pg_roles r on r.oid = x.grantee
      where p.object_name = 'ledger.reverse(uuid,text,text,text)' and x.privilege_type = 'EXECUTE'
        and x.grantee <> (select proowner from pg_proc where oid = 'ledger.reverse(uuid,text,text,text)'::regprocedure) loop
    execute format('grant execute on function ledger.reverse(uuid, text, text, text) to %s',
      case v_grantee when 'public' then 'public' else quote_ident(v_grantee) end);
  end loop;
end $$;

-- ── Privileges ────────────────────────────────────────────────────────────────
alter table ledger.usage_rates enable row level security;
alter table ledger.usage_lines enable row level security;
revoke all on table ledger.usage_rates, ledger.usage_lines from public, anon, authenticated, service_role;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'ledger_service') then
    revoke all on table ledger.usage_rates, ledger.usage_lines from ledger_service;
  end if;
end $$;
grant select on table ledger.usage_rates, ledger.usage_lines to service_role;
revoke all on function ledger._usage_rate_lock(text, boolean),
  ledger._usage_rate_at(text, timestamptz), ledger._usage_price(bigint, ledger.usage_rates),
  ledger._usage_time(timestamptz), ledger._usage_line_json(ledger.usage_lines), ledger._usage_accounts(uuid),
  atum_private.usage_rate_guard(), atum_private.usage_line_guard()
  from public, anon, authenticated, service_role;
revoke all on function ledger.charge_usage(uuid, text, text, text, bigint, timestamptz, timestamptz, text, text)
  from public, anon, authenticated;
grant execute on function ledger.charge_usage(uuid, text, text, text, bigint, timestamptz, timestamptz, text, text)
  to service_role;

commit;
