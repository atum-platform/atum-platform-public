-- 0314: hire a third (and later) agent for 60,000 Protons / 30 days.
--
-- Owner instruction 2026-10-26: a person's first two agents are free; creating
-- the third (and each later) requires a confirmed hire of 60,000 Protons per
-- 30 days, debited from their Proton wallet (the ledger, at the top-up rate).
-- Every agent that already exists when this migration applies is free forever.
--
-- Money (all Protons, no VND anywhere):
--   * price lives in atum_private.agent_hire_policy.price_micro_protons =
--     60,000,000,000 micro-Protons = 60,000 Protons.
--   * a new ledger API `ledger.charge` moves the price from the person's buckets
--     (promo, then earned, then paid) to the system `usage` account, recorded as
--     a normal ledger operation with kind `agent_hire` (first period) or
--     `agent_hire_renewal` (every later period). PR #690's atum.admin_report_money
--     groups ledger operations by kind, so these appear there unchanged.
--
-- Creation is refused server-side: atum.matrix_agent_create_begin refuses the
-- third+ agent with the closed code `hire_required` (price in Protons) unless the
-- client confirms; a confirmed create charges and creates the agent in one
-- transaction, idempotent on the creation request id. Renewal is pg_cron, every
-- 5 minutes, idempotent per period; a short balance pauses the agent (its cloud
-- turns are refused `hire_renewal_required`; the roster shows `hire.state =
-- 'paused'`) and a later successful debit resumes it. Retiring an agent stops
-- its renewals (no refund).
--
-- Rollback: supabase/rollbacks/0314_agent_hire_billing.down.sql.
begin;

-- ── Policy ────────────────────────────────────────────────────────────────────
create table atum_private.agent_hire_policy (
  singleton boolean primary key default true check (singleton),
  price_micro_protons bigint not null check (price_micro_protons = 60000000000),
  free_agents integer not null default 2 check (free_agents >= 0)
);
insert into atum_private.agent_hire_policy (price_micro_protons, free_agents) values (60000000000, 2);

-- ── Grandfathering ────────────────────────────────────────────────────────────
-- Every assistant row present at apply time is free forever; they never hire and
-- never count toward the hire threshold. This covers the owner and early testers.
alter table atum.assistants add column hire_grandfathered boolean not null default false;
update atum.assistants set hire_grandfathered = true;

-- ── Ledger kinds ──────────────────────────────────────────────────────────────
-- The coordinator's ledger kinds are the operation kinds themselves, so the owner
-- admin dashboard (PR #690) groups them without further work.
create table atum_private.agent_hire_predecessors (
  object_name text primary key,
  definition text not null,
  prosrc_md5 text,
  check (object_name in (
    'ledger.operations.operations_kind_check',
    'atum.matrix_agent_create_begin(uuid,uuid,text)',
    'atum.matrix_agent_create_finish(uuid,uuid,text,text,text)',
    'atum.matrix_agents_projection(uuid)',
    'atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)',
    'atum.matrix_model_hold(uuid,uuid,bigint,text)',
    'atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)'
  ))
);
alter table atum_private.agent_hire_predecessors enable row level security;
revoke all on table atum_private.agent_hire_predecessors from public, anon, authenticated, service_role;

do $$
declare v_definition text; v_kinds text[];
begin
  select pg_get_constraintdef(oid) into v_definition from pg_constraint
    where conname = 'operations_kind_check' and conrelid = 'ledger.operations'::regclass;
  if v_definition is null then
    raise exception '0314 refused: ledger.operations kinds are missing';
  end if;
  select array_agg(m[1] order by m[1]) into v_kinds
    from regexp_matches(v_definition, '''([a-z_]+)''::text', 'g') m;
  if v_kinds <> array['cloud_admission_settle','cloud_trial_grant','grant_promo','hold','release',
      'reverse','settle_purchase','settle_usage','topup']::text[]
     and v_kinds <> array['claw_back','cloud_admission_settle','cloud_trial_grant','grant_promo',
      'hold','release','reverse','settle_purchase','settle_usage','topup']::text[] then
    raise exception '0314 refused: ledger.operations kinds are not a reviewed pre-0314 set';
  end if;
  insert into atum_private.agent_hire_predecessors(object_name, definition)
    values ('ledger.operations.operations_kind_check', v_definition);
  alter table ledger.operations drop constraint operations_kind_check;
end $$;
do $$
declare v_definition text;
begin
  select definition into v_definition from atum_private.agent_hire_predecessors
    where object_name = 'ledger.operations.operations_kind_check';
  v_definition := regexp_replace(v_definition, '\]\)\)\)$',
    ', ''agent_hire''::text, ''agent_hire_renewal''::text])))');
  execute 'alter table ledger.operations add constraint operations_kind_check ' || v_definition;
end $$;

-- A direct, non-hold debit of the person's available buckets in spend order
-- (promo, earned, paid) to the system usage account. Idempotent by (kind, key).
-- Only the platform calls it: it cannot mint or refund, and it never overdraws.
create function ledger.charge(p_principal uuid, p_amount bigint, p_kind text, p_reference text, p_key text)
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
      or p_kind not in ('agent_hire', 'agent_hire_renewal')
      or p_reference is null or length(p_reference) not between 1 and 200 then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  r := ledger._replay(p_kind, p_key, fp);
  if r is not null then return r; end if;
  a := ledger._accounts(p_principal);
  perform ledger._lock(ledger._ids(a) || usage);
  select balance into b_promo from ledger.pgledger_accounts where id = a.promo;
  select balance into b_earned from ledger.pgledger_accounts where id = a.earned;
  select balance into b_paid from ledger.pgledger_accounts where id = a.paid;
  if b_promo + b_earned + b_paid < p_amount then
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
revoke all on function ledger.charge(uuid, bigint, text, text, text) from public;
grant execute on function ledger.charge(uuid, bigint, text, text, text) to service_role;

-- ── Seats ─────────────────────────────────────────────────────────────────────
-- One row per hired assistant. Paused means a renewal debit failed (short balance);
-- the assistant is never deleted. Retirement cancels renewals via the trigger.
create table atum_private.agent_hire_seats (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals (id) on delete restrict,
  assistant_id uuid not null unique references atum.assistants (id) on delete restrict,
  price_micro_protons bigint not null check (price_micro_protons = 60000000000),
  billing_anchor timestamptz not null,
  period_number integer not null default 1 check (period_number > 0),
  period_start timestamptz not null,
  period_end timestamptz not null check (period_end > period_start),
  renewal_enabled boolean not null default true,
  renewal_error text check (renewal_error in ('insufficient_protons')),
  next_attempt_at timestamptz not null,
  created_at timestamptz not null default clock_timestamp()
);
create index agent_hire_seats_due on atum_private.agent_hire_seats (next_attempt_at) where renewal_enabled;
alter table atum_private.agent_hire_seats enable row level security;
revoke all on table atum_private.agent_hire_seats from public, anon, authenticated, service_role;

create function atum_private.agent_seat_period_end(anchor timestamptz, period_number integer)
returns timestamptz language sql immutable set search_path = pg_catalog, pg_temp as $$
  select anchor + make_interval(days => 30 * period_number);
$$;

-- A seat is paused only once a renewal debit has actually failed (short balance).
-- Between the period end and the first renewal attempt (within five minutes) the
-- agent stays active; a failed attempt sets the error and the pause takes effect.
create function atum_private.agent_seat_paused(s atum_private.agent_hire_seats)
returns boolean language sql stable set search_path = pg_catalog, pg_temp as $$
  select s.renewal_error is not null and s.period_end <= clock_timestamp();
$$;

-- The roster's per-agent hire state. Null (no seat) means free. `state` is
-- `active` or `paused`; a paused agent shows the renew prompt, never a deleted one.
create function atum_private.agent_seat_projection(p_assistant uuid)
returns jsonb language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'state', case when atum_private.agent_seat_paused(h) then 'paused' else 'active' end,
    'price_protons', h.price_micro_protons / 1000000,
    'period_end', h.period_end,
    'renewal_error', h.renewal_error))
  from atum_private.agent_hire_seats h where h.assistant_id = p_assistant;
$$;

-- The Founder never hires (0187's account_verifications role='founder'). Guarded
-- so this applies cleanly before 0187 has landed; once it lands the Founder is
-- excluded automatically.
create function atum_private.agent_hire_founder(p_owner uuid) returns boolean
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if to_regclass('atum_private.account_verifications') is null then return false; end if;
  return exists (select 1 from atum_private.account_verifications
    where principal = p_owner and role = 'founder');
end $$;

-- Hire is required when the person already holds `free_agents` active,
-- non-grandfathered assistants. Official/app bots are not assistants rows; the
-- default assistant counts (it is the first free agent).
create function atum_private.agent_hire_required(p_owner uuid) returns boolean
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare active_count bigint; v_free_agents integer;
begin
  if atum_private.agent_hire_founder(p_owner) then return false; end if;
  select free_agents into v_free_agents from atum_private.agent_hire_policy where singleton;
  select count(*) into active_count from atum.assistants s
    where s.owner_principal = p_owner and s.status = 'active' and not s.hire_grandfathered;
  return active_count >= v_free_agents;
end $$;

-- ── Creation enforcement ──────────────────────────────────────────────────────
alter table atum_private.matrix_agent_create_requests
  add column hire_confirmed boolean not null default false;

-- Capture and clone every body 0314 wraps. Production intentionally has 0192
-- held, while a full replay has it, so create_begin has two reviewed hashes.
-- The other entries currently have one shared reviewed predecessor. Rollback
-- executes these stored definitions, restoring the exact body that was present.
do $$
declare
  entry record;
  v_oid oid;
  v_hash text;
  v_definition text;
begin
  for entry in select * from (values
    ('atum.matrix_agent_create_begin(uuid,uuid,text)',
      'atum_private.agent_hire_pre_create_begin',
      array['c1d49fd0bbbca496083be67fb7a32d98','ec765fdfb4c995165f0c529e3e1a7987']),
    ('atum.matrix_agent_create_finish(uuid,uuid,text,text,text)',
      'atum_private.agent_hire_pre_create_finish',
      array['5202252fd7f1fed6c261fb1191388381']),
    ('atum.matrix_agents_projection(uuid)',
      'atum_private.agent_hire_pre_agents_projection',
      array['4379d636c517bdb79adc3c264d4df2cf']),
    ('atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)',
      'atum_private.agent_hire_pre_cloud_admission_reserve',
      array['698abe1934a5e708094e687cdbcf019d']),
    ('atum.matrix_model_hold(uuid,uuid,bigint,text)',
      'atum_private.agent_hire_pre_matrix_model_hold',
      array['6940cc2a0b2b980649cc84dcea5930d7']),
    ('atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)',
      'atum_private.agent_hire_pre_wallet_history',
      array['0c249dfe792c96cd8275268b48187ee2'])
  ) as expected(signature, backup_name, allowed_hashes)
  loop
    v_oid := to_regprocedure(entry.signature);
    if v_oid is null then raise exception '0314 refused: missing predecessor %', entry.signature; end if;
    select md5(prosrc), pg_get_functiondef(oid) into v_hash, v_definition from pg_proc where oid=v_oid;
    if not (v_hash=any(entry.allowed_hashes)) then
      raise exception '0314 refused: unreviewed predecessor % md5 %', entry.signature, v_hash;
    end if;
    insert into atum_private.agent_hire_predecessors(object_name,definition,prosrc_md5)
      values(entry.signature,v_definition,v_hash);
    v_definition := regexp_replace(v_definition,
      '^CREATE OR REPLACE FUNCTION [^(]+', 'CREATE OR REPLACE FUNCTION '||entry.backup_name);
    execute v_definition;
  end loop;
end $$;

revoke all on function atum_private.agent_hire_pre_create_begin(uuid,uuid,text),
  atum_private.agent_hire_pre_create_finish(uuid,uuid,text,text,text),
  atum_private.agent_hire_pre_agents_projection(uuid),
  atum_private.agent_hire_pre_cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer),
  atum_private.agent_hire_pre_matrix_model_hold(uuid,uuid,bigint,text),
  atum_private.agent_hire_pre_wallet_history(uuid,integer,timestamptz,uuid)
  from public,anon,authenticated,service_role;

-- Wrap whichever reviewed create_begin body is installed. The predecessor owns
-- name validation (0146 in production, 0192 in a full replay); 0314 owns only
-- the hire confirmation and balance gate.
create or replace function atum.matrix_agent_create_begin(p_owner uuid, p_request uuid, p_name text,
  p_hire_confirmed boolean) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.matrix_agent_create_requests;
  v_required boolean;
  v_price bigint;
  v_result jsonb;
begin
  -- The captured body owns input/name validation, suspension, request binding,
  -- quota and the owner-scoped advisory lock. Run it before the hire gate so
  -- those established refusals cannot be replaced by a billing refusal. A
  -- gate raised below rolls back a request the predecessor just inserted.
  v_result := atum_private.agent_hire_pre_create_begin(p_owner,p_request,p_name);
  -- A bound replay has already validated the stored request/name pair and must
  -- never become a fresh hire or a second charge merely because the owner now
  -- has more agents than when the request was first bound.
  if v_result->>'state' = 'bound' then return v_result; end if;
  select * into r from atum_private.matrix_agent_create_requests
    where owner = p_owner and request = p_request;
  if not found then raise exception 'matrix_invalid'; end if;
  v_required := atum_private.agent_hire_required(p_owner);
  if v_required then select price_micro_protons into v_price from atum_private.agent_hire_policy where singleton; end if;
  if v_required and not (coalesce(r.hire_confirmed,false) or p_hire_confirmed) then
    raise exception 'hire_required' using errcode = 'PT409',
      detail = jsonb_build_object('price_protons', v_price / 1000000,
        'price_micro_protons', v_price)::text;
  end if;
  if v_required and (ledger.balances(p_owner)->>'available')::bigint < v_price then
    raise exception 'ledger_insufficient_protons' using errcode = 'P0001',
      detail = jsonb_build_object('price_protons', v_price / 1000000,
        'price_micro_protons', v_price)::text;
  end if;
  if v_required and p_hire_confirmed then
    update atum_private.matrix_agent_create_requests set hire_confirmed=true
      where owner=p_owner and request=p_request;
  end if;
  return v_result;
end $$;

-- The 3-argument signature (0146/0192) stays as a no-confirmation wrapper: an older
-- caller that omits the confirmation is refused exactly as a client showing no consent.
-- The exact 3-arg match resolves ahead of the defaulted 4-arg.
create or replace function atum.matrix_agent_create_begin(p_owner uuid, p_request uuid, p_name text) returns jsonb
language sql security definer set search_path = pg_catalog, pg_temp as $$
  select atum.matrix_agent_create_begin(p_owner, p_request, p_name, false);
$$;

-- The predecessor's finish body plus the hire gate and debit: on the first
-- finish of a confirmed request the agent is created and the first period is
-- charged in one transaction. A replay of the same request charges nothing.
create or replace function atum.matrix_agent_create_finish(p_owner uuid, p_request uuid,
  p_issuer text, p_mas_user text, p_matrix_user text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.matrix_agent_create_requests;
  v_assistant uuid;
  v_price bigint;
  v_required boolean;
  v_result jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('matrix-agent-create:' || p_owner::text, 146));
  select * into r from atum_private.matrix_agent_create_requests where owner = p_owner and request = p_request for update;
  -- An already-bound request replays through the predecessor (its bound answer
  -- verifies the binding): no hire gate, no new charge, exactly as the reviewed
  -- finish body answered the bound path before every hire check.
  if found and r.agent is not null then
    return atum_private.agent_hire_pre_create_finish(
      p_owner,p_request,p_issuer,p_mas_user,p_matrix_user);
  end if;
  -- The predecessor owns request/input validation, suspension, identity binding
  -- and agent creation. Only after it succeeds does 0314 decide whether that
  -- newly-created assistant is beyond the free allowance. Any billing refusal
  -- below aborts this transaction and rolls the predecessor's writes back.
  v_result := atum_private.agent_hire_pre_create_finish(
    p_owner,p_request,p_issuer,p_mas_user,p_matrix_user);
  select * into r from atum_private.matrix_agent_create_requests
    where owner = p_owner and request = p_request for update;
  if not found or r.agent is null then raise exception 'matrix_conflict'; end if;
  select not atum_private.agent_hire_founder(p_owner)
      and (select count(*) from atum.assistants a
        where a.owner_principal = p_owner and a.status = 'active'
          and not a.hire_grandfathered) > policy.free_agents
    into v_required
    from atum_private.agent_hire_policy policy where policy.singleton;
  if v_required then
    select price_micro_protons into v_price from atum_private.agent_hire_policy where singleton;
  end if;
  if v_required and not r.hire_confirmed then
    raise exception 'hire_required' using errcode = 'PT409',
      detail = jsonb_build_object('price_protons', v_price / 1000000,
        'price_micro_protons', v_price)::text;
  end if;
  if v_required and r.hire_confirmed then
    if (ledger.balances(p_owner)->>'available')::bigint < v_price then
      raise exception 'ledger_insufficient_protons' using errcode = 'P0001',
        detail = jsonb_build_object('price_protons', v_price / 1000000,
          'price_micro_protons', v_price)::text;
    end if;
  end if;
  if v_required and r.hire_confirmed then
    select a.id into v_assistant from atum.assistants a
      join atum_private.matrix_agent_create_requests q on q.agent=a.principal
      where q.owner=p_owner and q.request=p_request and a.owner_principal=p_owner;
    if v_assistant is null then raise exception 'matrix_conflict'; end if;
    -- Idempotent on the creation request: a retried finish replays this debit.
    perform ledger.charge(p_owner, v_price, 'agent_hire', 'agent-seat:' || v_assistant::text || ':1',
      'seat-hire:' || p_owner::text || ':' || p_request::text);
    insert into atum_private.agent_hire_seats (owner, assistant_id, price_micro_protons, billing_anchor,
      period_number, period_start, period_end, next_attempt_at)
      values (p_owner, v_assistant, v_price, clock_timestamp(), 1, clock_timestamp(),
        clock_timestamp() + interval '30 days', clock_timestamp() + interval '30 days')
      on conflict (assistant_id) do nothing;
  end if;
  return v_result;
end $$;

-- ── Roster projection ─────────────────────────────────────────────────────────
-- 0244's body plus the per-agent `hire` key, so the desktop shows the paused
-- banner and the "Gia hạn" affordance. Additive: older clients ignore it.
create or replace function atum.matrix_agents_projection(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare result jsonb; item jsonb; output jsonb := '[]'::jsonb; v_assistant uuid;
begin
  result := atum_private.agent_hire_pre_agents_projection(p_owner);
  for item in select value from jsonb_array_elements(result) loop
    select id into v_assistant from atum.assistants
      where owner_principal=p_owner and principal=(item->>'principal')::uuid;
    output := output || jsonb_build_array(item || jsonb_build_object(
      'hire',atum_private.agent_seat_projection(v_assistant)));
  end loop;
  return output;
end $$;

-- ── Renewal ───────────────────────────────────────────────────────────────────
create function atum_private.renew_agent_seat(p_seat uuid) returns text
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare s atum_private.agent_hire_seats; attempt_time timestamptz := clock_timestamp();
  next_end timestamptz;
begin
  select * into s from atum_private.agent_hire_seats where id = p_seat for update;
  if not found or not s.renewal_enabled or s.next_attempt_at > attempt_time then return 'not_due'; end if;
  if s.period_end > attempt_time then return 'not_due'; end if;
  if not exists (select 1 from atum.assistants where id = s.assistant_id and owner_principal = s.owner and status = 'active') then
    update atum_private.agent_hire_seats set renewal_enabled = false where id = s.id;
    return 'retired';
  end if;
  next_end := case when s.period_end < attempt_time
    then greatest(s.period_end + interval '30 days', attempt_time + interval '30 days')
    else s.period_end + interval '30 days' end;
  begin
    -- Idempotent per (seat, period): a retry of the same period replays, never double-charges.
    perform ledger.charge(s.owner, s.price_micro_protons, 'agent_hire_renewal',
      'agent-seat:' || s.assistant_id::text || ':' || (s.period_number + 1)::text,
      'seat-renewal:' || s.id::text || ':' || (s.period_number + 1)::text);
    update atum_private.agent_hire_seats set period_number = period_number + 1,
      period_start = case when s.period_end < attempt_time then attempt_time else s.period_end end,
      period_end = next_end,
      renewal_error = null,
      next_attempt_at = next_end
      where id = s.id;
    return 'renewed';
  exception when raise_exception or object_not_in_prerequisite_state then
    if sqlerrm not in ('ledger_insufficient_protons', 'ledger_unknown_principal') then raise; end if;
    update atum_private.agent_hire_seats set renewal_error = 'insufficient_protons',
      next_attempt_at = attempt_time + interval '15 minutes' where id = s.id;
    return 'insufficient_protons';
  end;
end $$;

-- Scheduler CALL only (commits per seat). pg_cron asks every five minutes; a
-- short balance retries in 15 minutes, so a later top-up auto-resumes.
create procedure atum.renew_due_agent_seats(batch_size integer default 100)
language plpgsql security invoker as $$
declare entry record; outcome text;
begin
  if batch_size is null or batch_size not between 1 and 100 then raise exception 'invalid_request' using errcode='22023'; end if;
  for entry in select id from atum_private.agent_hire_seats
    where renewal_enabled and next_attempt_at <= clock_timestamp() order by next_attempt_at, id limit batch_size loop
    begin
      outcome := atum_private.renew_agent_seat(entry.id);
    exception when others then
      update atum_private.agent_hire_seats set next_attempt_at = clock_timestamp() + interval '15 minutes'
        where id = entry.id;
      outcome := 'renewal_unavailable';
      raise warning 'agent seat renewal failed: % (%)', entry.id, sqlstate;
    end;
    commit;
  end loop;
end $$;

-- The "Gia hạn" button: resume a paused agent by charging the next period now.
-- Idempotent on the caller's request id; short balance refuses with the same
-- ledger code the top-up flow already understands.
create function atum.agent_hire_renew(p_owner uuid, p_assistant uuid, p_idempotency_key uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare s atum_private.agent_hire_seats; attempt_time timestamptz := clock_timestamp();
  next_end timestamptz; v_price bigint;
begin
  if p_assistant is null or p_idempotency_key is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into s from atum_private.agent_hire_seats where assistant_id = p_assistant and owner = p_owner for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if not s.renewal_enabled or not exists (select 1 from atum.assistants
      where id = s.assistant_id and owner_principal = s.owner and status = 'active') then
    raise exception 'matrix_denied';
  end if;
  if s.period_end > attempt_time and s.renewal_error is null then
    return atum_private.agent_seat_projection(s.assistant_id);
  end if;
  select price_micro_protons into v_price from atum_private.agent_hire_policy where singleton;
  next_end := case when s.period_end < attempt_time
    then greatest(s.period_end + interval '30 days', attempt_time + interval '30 days')
    else s.period_end + interval '30 days' end;
  perform ledger.charge(s.owner, v_price, 'agent_hire_renewal',
    'agent-seat:' || s.assistant_id::text || ':' || (s.period_number + 1)::text,
    'seat-renewal:' || s.id::text || ':' || (s.period_number + 1)::text);
  update atum_private.agent_hire_seats set period_number = period_number + 1,
    period_start = case when s.period_end < attempt_time then attempt_time else s.period_end end,
    period_end = next_end, renewal_error = null,
    next_attempt_at = next_end where id = s.id;
  return atum_private.agent_seat_projection(s.assistant_id);
end $$;

-- ── Retirement cancels renewals ───────────────────────────────────────────────
create function atum_private.agent_seat_cancel_on_retire() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if tg_op = 'UPDATE' and new.status = 'retired' and old.status = 'active' then
    update atum_private.agent_hire_seats set renewal_enabled = false where assistant_id = new.id;
  end if;
  return new;
end $$;
create trigger agent_seat_cancel_on_retire after update on atum.assistants
  for each row execute function atum_private.agent_seat_cancel_on_retire();

-- ── Cloud turn pause gate ─────────────────────────────────────────────────────
-- A paused agent (a failed renewal) cannot start a cloud turn. The capture
-- block above already refused any cloud_admission_reserve other than 0268's
-- reviewed body (698abe19…) and cloned the installed one; this wrapper
-- preserves that body's validation and advisory-lock order before adding the
-- paused-seat gate. Lost-response replay and conflict handling stay in the
-- predecessor, so a replay of an already-reserved or already-denied key keeps
-- its original result even when the seat paused after the original call.
create or replace function atum.cloud_admission_reserve(p_owner uuid, p_agent uuid, p_subject jsonb, p_key text,
  p_ceiling bigint, p_compute_seconds integer) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_fp text := ledger._fingerprint(jsonb_build_array(p_owner,p_agent,p_subject,p_ceiling,p_compute_seconds));
  v_day date;
begin
  if p_subject is null or jsonb_typeof(p_subject) <> 'object'
      or p_key is null or length(p_key) not between 1 and 200
      or p_ceiling is null or p_ceiling <= 0
      or p_compute_seconds is null or p_compute_seconds not between 1 and 86400 then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
  -- Keep 0268's lock order before observing replay state or storing the pause
  -- denial. Two concurrent copies of a new paused request then serialize on the
  -- admission key and the second replays the first instead of racing its insert.
  v_day := (clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date;
  perform pg_advisory_xact_lock(hashtextextended(
    'matrix_model_daily_cap:' || p_agent::text || ':' || to_char(v_day, 'YYYY-MM-DD'), 0));
  perform pg_advisory_xact_lock(hashtextextended('cloud_admission:' || p_key, 0));
  if exists (select 1 from atum.cloud_admission_reservations where idempotency_key=p_key)
      or exists (select 1 from atum.cloud_admission_denials where idempotency_key=p_key) then
    return atum_private.agent_hire_pre_cloud_admission_reserve(
      p_owner,p_agent,p_subject,p_key,p_ceiling,p_compute_seconds);
  end if;
  if exists (select 1 from atum_private.agent_hire_seats h
      join atum.assistants a on a.id=h.assistant_id
      where h.owner=p_owner and a.principal=p_agent and atum_private.agent_seat_paused(h)) then
    return atum_private.cloud_admission_denied(p_key,v_fp,'hire_renewal_required');
  end if;
  return atum_private.agent_hire_pre_cloud_admission_reserve(
    p_owner,p_agent,p_subject,p_key,p_ceiling,p_compute_seconds);
end $$;

-- ── Mac pause gate ────────────────────────────────────────────────────────────
-- The same gate on the Matrix Mac hold path. The capture block above refused
-- any matrix_model_hold other than 0269's reviewed body (6940cc2a…) and cloned
-- the installed one. An already-attributed request replays through the
-- predecessor even if the seat paused after the original hold.
create or replace function atum.matrix_model_hold(p_owner uuid, p_agent uuid, p_amount bigint, p_key text)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  -- Preserve 0269's input refusal before the renewal pause gate, as the cloud
  -- wrapper above does. Replays already bypass the gate through the attribution
  -- check and are fully validated by the predecessor.
  if p_owner is null or p_agent is null or p_amount is null or p_amount <= 0
      or p_key is null or length(p_key) not between 1 and 200 then
    raise exception 'matrix_invalid' using errcode = 'P0001';
  end if;
  if not exists (select 1 from atum_private.matrix_model_usage_attributions
      where owner=p_owner and request_key=p_key)
      and exists (select 1 from atum_private.agent_hire_seats h
        join atum.assistants a on a.id=h.assistant_id
        where h.owner=p_owner and a.principal=p_agent and atum_private.agent_seat_paused(h)) then
    raise exception 'hire_renewal_required' using errcode='P0001';
  end if;
  return atum_private.agent_hire_pre_matrix_model_hold(p_owner,p_agent,p_amount,p_key);
end $$;

-- Add hire debits to the owner's wallet history; 0151 is the current reviewed body.
do $$ begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)')))
      <> '0c249dfe792c96cd8275268b48187ee2' then
    raise exception '0314 refused: matrix_wallet_history is not 0151''s reviewed body';
  end if;
end $$;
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
  ), moved as (
    select (t.metadata->>'operation')::uuid id,max(e.created_at) at,
      case t.metadata->>'kind' when 'topup' then 'topup' when 'grant_promo' then 'grant'
        when 'settle_purchase' then 'sale' when 'agent_hire' then 'agent_hire'
        when 'agent_hire_renewal' then 'agent_hire_renewal' else 'reversal' end kind,
      'completed' status,sum(e.amount)::bigint amount,max(t.metadata->>'reference') reference,null::timestamptz closed_at
    from ledger.pgledger_entries e join ledger.pgledger_transfers t on t.id=e.transfer_id
    where e.account_id in(a.paid,a.earned,a.promo) and t.metadata->>'kind' in
      ('topup','grant_promo','settle_purchase','reverse','agent_hire','agent_hire_renewal')
    group by t.metadata->>'operation',t.metadata->>'kind'
  ), activity as (select * from holds union all select * from moved where p_before_at is null or (at,id)<(p_before_at,p_before_id))
  select coalesce(jsonb_agg(jsonb_build_object('id',x.id,'at',x.at,'kind',x.kind,'status',x.status,
    'amount',x.amount,'reference',x.reference,'closed_at',x.closed_at) order by x.at desc,x.id desc),'[]'::jsonb)
    into result from(select * from activity order by at desc,id desc limit p_limit)x;
  return result;
end $$;

-- ── Privileges ────────────────────────────────────────────────────────────────
revoke all on function atum_private.agent_seat_period_end(timestamptz, integer),
  atum_private.agent_seat_paused(atum_private.agent_hire_seats),
  atum_private.agent_seat_projection(uuid), atum_private.agent_hire_founder(uuid),
  atum_private.agent_hire_required(uuid), atum_private.renew_agent_seat(uuid),
  atum_private.agent_seat_cancel_on_retire() from public, anon, authenticated, service_role;
revoke all on function atum.matrix_agent_create_begin(uuid, uuid, text, boolean),
  atum.matrix_agent_create_finish(uuid, uuid, text, text, text),
  atum.matrix_agents_projection(uuid), atum.agent_hire_renew(uuid, uuid, uuid),
  atum.cloud_admission_reserve(uuid, uuid, jsonb, text, bigint, integer)
  from public, anon, authenticated;
grant execute on function atum.matrix_agent_create_begin(uuid, uuid, text, boolean),
  atum.matrix_agent_create_finish(uuid, uuid, text, text, text),
  atum.matrix_agents_projection(uuid), atum.agent_hire_renew(uuid, uuid, uuid),
  atum.cloud_admission_reserve(uuid, uuid, jsonb, text, bigint, integer) to service_role;
revoke all on procedure atum.renew_due_agent_seats(integer) from public, anon, authenticated, service_role;

select cron.schedule('atum-agent-seat-renewals', '*/5 * * * *', 'call atum.renew_due_agent_seats(100)');

commit;
