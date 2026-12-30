-- 0271 — cloud-controlled roster presentation policy.
--
-- Owner requirement (2026-10-21): the default roster and the four presentation
-- placeholders (VNeID, VssID, eTax Mobile, Thật Space) must be controlled from
-- the server for the kind of account, while a person's Matrix-owned hide/show
-- (`io.atum.app_shortcut.<appId>`) and pin (`m.favourite`) always win. This
-- migration stores only presentation (`roster_default`, `roster_order`, an
-- optional `roster_state`) and never touches a Matrix account, room, consent,
-- link, launch or provider row.
--
-- Why an explicit operator audience instead of a fact-derived cohort: this
-- platform has no durable per-principal beta/internal fact. `atum.has_beta_access`
-- is `auth.users`/invite scoped, and 0135 records that a Matrix principal is not
-- an `auth.users` row; `account_verifications` is trust (tier/role), not an
-- audience. So the only honest inputs are an explicit operator assignment on an
-- active human principal (`internal`) and the `public` fallback. There is no
-- client-selected cohort, no customer-segmentation vocabulary and no rules
-- engine. Every policy row is an explicit operator write; a new app or the
-- public audience is never auto-enabled. No placeholder row is seeded: the four
-- presentation-only entries appear only after an operator explicitly writes
-- their coming-soon rows at rollout. A policy row creates no app, version, bot,
-- room, eligible-launch row or consent.
--
-- Reads return one effective value per entry for the authenticated owner. The
-- shell merges it into the catalog/official-account answer; clients never see
-- the audience or any policy rule.
--
-- Rollback: supabase/rollbacks/0271_roster_policy.down.sql.

begin;
set local lock_timeout = '10s';

create table atum_private.roster_policy (
  entry_kind text not null check (entry_kind in ('app', 'official_account')),
  entry_id text not null check (char_length(entry_id) between 1 and 64),
  audience text not null check (audience in ('internal', 'public')),
  roster_default boolean not null,
  roster_order integer not null check (roster_order between 0 and 2147483647),
  roster_state text not null check (roster_state in ('available', 'coming_soon')),
  generation bigint not null default 1 check (generation > 0),
  reason text not null check (char_length(btrim(reason)) between 1 and 200),
  updated_by text not null check (char_length(btrim(updated_by)) between 1 and 200),
  updated_at timestamptz not null default now(),
  primary key (entry_kind, entry_id, audience),
  check (entry_kind <> 'app'
    or entry_id ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'),
  check (entry_kind <> 'official_account' or entry_id = 'founder')
);

-- A narrow, explicit operator assignment. `public` is the fallback and is not
-- assignable; no other audience vocabulary exists in this slice.
create table atum_private.roster_audience_assignments (
  principal uuid primary key references atum.principals (id) on delete cascade,
  audience text not null check (audience = 'internal'),
  generation bigint not null default 1 check (generation > 0),
  reason text not null check (char_length(btrim(reason)) between 1 and 200),
  assigned_by text not null check (char_length(btrim(assigned_by)) between 1 and 200),
  assigned_at timestamptz not null default now()
);

-- Append-only operator audit, unique per operator request so a replay is either
-- the same change or a conflict. It records presentation values only.
create table atum_private.roster_policy_events (
  id bigint generated always as identity primary key,
  operator text not null check (char_length(btrim(operator)) between 1 and 128),
  request uuid not null,
  action text not null check (action in ('policy_set', 'policy_cleared', 'audience_assigned', 'audience_cleared')),
  entry_kind text,
  entry_id text,
  audience text,
  from_value jsonb,
  to_value jsonb,
  generation bigint,
  reason text not null check (char_length(btrim(reason)) between 1 and 200),
  created_at timestamptz not null default now(),
  unique (operator, request)
);

alter table atum_private.roster_policy enable row level security;
alter table atum_private.roster_audience_assignments enable row level security;
alter table atum_private.roster_policy_events enable row level security;
revoke all on atum_private.roster_policy, atum_private.roster_audience_assignments,
  atum_private.roster_policy_events
  from public, anon, authenticated, service_role;

-- ── Validation and locks ────────────────────────────────────────────────────────────────

create function atum_private.roster_policy_valid(
  p_entry_kind text, p_entry_id text, p_audience text, p_roster_default boolean,
  p_roster_order integer, p_roster_state text)
returns void
language plpgsql immutable set search_path = pg_catalog, pg_temp as $$
begin
  if p_entry_kind is null or p_entry_kind not in ('app', 'official_account')
    or p_entry_id is null or char_length(p_entry_id) not between 1 and 64
    or (p_entry_kind = 'app'
      and p_entry_id !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
    or (p_entry_kind = 'official_account' and p_entry_id <> 'founder')
    or p_audience is null or p_audience not in ('internal', 'public')
    or p_roster_default is null
    or p_roster_order is null or p_roster_order not between 0 and 2147483647
    or p_roster_state is null or p_roster_state not in ('available', 'coming_soon') then
    raise exception 'roster_policy_invalid' using errcode = '22023';
  end if;
end $$;

create function atum_private.roster_policy_operator_valid(p_operator text, p_reason text)
returns void
language plpgsql immutable set search_path = pg_catalog, pg_temp as $$
begin
  if p_operator is null or p_operator !~ '^[A-Za-z0-9._@:+-]{1,128}$' or p_operator like 'migration:%'
    or p_reason is null or char_length(btrim(p_reason)) not between 1 and 200 then
    raise exception 'roster_policy_invalid' using errcode = '22023';
  end if;
end $$;

create function atum_private.roster_policy_request_lock(p_operator text, p_request uuid)
returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if p_request is null then raise exception 'roster_policy_invalid' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.roster_policy.request:' || p_operator || ':' || p_request::text, 0));
end $$;

create function atum_private.roster_policy_entry_lock(
  p_entry_kind text, p_entry_id text, p_audience text)
returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.roster_policy.entry:' || p_entry_kind || ':' || p_entry_id || ':' || p_audience, 0));
end $$;

create function atum_private.roster_policy_request_conflict() returns void
language plpgsql immutable set search_path = pg_catalog, pg_temp as $$
begin
  raise exception 'roster_policy_request_conflict' using errcode = 'PT409';
end $$;

-- ── Operator writes (service_role only) ─────────────────────────────────────────────────

create function atum.roster_policy_set(
  p_operator text, p_request uuid, p_entry_kind text, p_entry_id text, p_audience text,
  p_roster_default boolean, p_roster_order integer, p_roster_state text, p_reason text)
returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_from atum_private.roster_policy;
  v_event atum_private.roster_policy_events;
  v_to jsonb;
  v_generation bigint;
  v_had boolean;
  v_from_value jsonb;
begin
  perform atum_private.roster_policy_operator_valid(p_operator, p_reason);
  perform atum_private.roster_policy_valid(p_entry_kind, p_entry_id, p_audience,
    p_roster_default, p_roster_order, p_roster_state);
  v_to := jsonb_build_object('roster_default', p_roster_default,
    'roster_order', p_roster_order, 'roster_state', p_roster_state);
  perform atum_private.roster_policy_request_lock(p_operator, p_request);
  select * into v_event from atum_private.roster_policy_events e
    where e.operator = p_operator and e.request = p_request;
  if found then
    if v_event.action <> 'policy_set'
      or v_event.entry_kind is distinct from p_entry_kind
      or v_event.entry_id is distinct from p_entry_id
      or v_event.audience is distinct from p_audience
      or v_event.to_value is distinct from v_to then
      perform atum_private.roster_policy_request_conflict();
    end if;
    return jsonb_build_object('entry_kind', p_entry_kind, 'entry_id', p_entry_id,
      'audience', p_audience, 'roster_default', p_roster_default, 'roster_order', p_roster_order,
      'roster_state', p_roster_state, 'generation', v_event.generation, 'replayed', true);
  end if;
  perform atum_private.roster_policy_entry_lock(p_entry_kind, p_entry_id, p_audience);
  select * into v_from from atum_private.roster_policy p
    where p.entry_kind = p_entry_kind and p.entry_id = p_entry_id and p.audience = p_audience
    for update;
  v_had := found;
  if v_had then
    v_from_value := jsonb_build_object('roster_default', v_from.roster_default,
      'roster_order', v_from.roster_order, 'roster_state', v_from.roster_state);
    v_generation := v_from.generation
      + case when v_from.roster_default = p_roster_default and v_from.roster_order = p_roster_order
          and v_from.roster_state = p_roster_state then 0 else 1 end;
  else
    v_generation := 1;
    v_from_value := null;
  end if;
  -- Setting identical values again changes nothing (the request is still audited);
  -- a real change advances the generation.
  if not v_had then
    insert into atum_private.roster_policy (entry_kind, entry_id, audience, roster_default,
        roster_order, roster_state, generation, reason, updated_by)
      values (p_entry_kind, p_entry_id, p_audience, p_roster_default, p_roster_order,
        p_roster_state, v_generation, p_reason, p_operator);
  elsif v_generation > v_from.generation then
    update atum_private.roster_policy p
      set roster_default = p_roster_default, roster_order = p_roster_order,
        roster_state = p_roster_state, generation = v_generation,
        reason = p_reason, updated_by = p_operator, updated_at = now()
      where p.entry_kind = p_entry_kind and p.entry_id = p_entry_id and p.audience = p_audience;
  end if;
  insert into atum_private.roster_policy_events (operator, request, action, entry_kind, entry_id,
      audience, from_value, to_value, generation, reason)
    values (p_operator, p_request, 'policy_set', p_entry_kind, p_entry_id, p_audience,
      v_from_value, v_to, v_generation, p_reason);
  return jsonb_build_object('entry_kind', p_entry_kind, 'entry_id', p_entry_id,
    'audience', p_audience, 'roster_default', p_roster_default, 'roster_order', p_roster_order,
    'roster_state', p_roster_state, 'generation', v_generation, 'replayed', false);
end $$;

create function atum.roster_policy_clear(
  p_operator text, p_request uuid, p_entry_kind text, p_entry_id text, p_audience text, p_reason text)
returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_from atum_private.roster_policy;
  v_event atum_private.roster_policy_events;
  v_generation bigint;
  v_had boolean;
  v_from_value jsonb;
begin
  perform atum_private.roster_policy_operator_valid(p_operator, p_reason);
  perform atum_private.roster_policy_valid(p_entry_kind, p_entry_id, p_audience,
    true, 0, 'available');
  perform atum_private.roster_policy_request_lock(p_operator, p_request);
  select * into v_event from atum_private.roster_policy_events e
    where e.operator = p_operator and e.request = p_request;
  if found then
    if v_event.action <> 'policy_cleared'
      or v_event.entry_kind is distinct from p_entry_kind
      or v_event.entry_id is distinct from p_entry_id
      or v_event.audience is distinct from p_audience
      or v_event.to_value is not null then
      perform atum_private.roster_policy_request_conflict();
    end if;
    return jsonb_build_object('entry_kind', p_entry_kind, 'entry_id', p_entry_id,
      'audience', p_audience, 'cleared', true, 'generation', v_event.generation, 'replayed', true);
  end if;
  perform atum_private.roster_policy_entry_lock(p_entry_kind, p_entry_id, p_audience);
  select * into v_from from atum_private.roster_policy p
    where p.entry_kind = p_entry_kind and p.entry_id = p_entry_id and p.audience = p_audience
    for update;
  v_had := found;
  if v_had then
    v_generation := v_from.generation;
    v_from_value := jsonb_build_object('roster_default', v_from.roster_default,
      'roster_order', v_from.roster_order, 'roster_state', v_from.roster_state);
    delete from atum_private.roster_policy p
      where p.entry_kind = p_entry_kind and p.entry_id = p_entry_id and p.audience = p_audience;
  else
    v_generation := 0;
    v_from_value := null;
  end if;
  insert into atum_private.roster_policy_events (operator, request, action, entry_kind, entry_id,
      audience, from_value, to_value, generation, reason)
    values (p_operator, p_request, 'policy_cleared', p_entry_kind, p_entry_id, p_audience,
      v_from_value, null, v_generation, p_reason);
  return jsonb_build_object('entry_kind', p_entry_kind, 'entry_id', p_entry_id,
    'audience', p_audience, 'cleared', true, 'generation', v_generation, 'replayed', false);
end $$;

create function atum.roster_audience_assign(
  p_operator text, p_request uuid, p_principal uuid, p_reason text)
returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_event atum_private.roster_policy_events;
  v_assignment atum_private.roster_audience_assignments;
  v_to jsonb;
  v_generation bigint;
begin
  perform atum_private.roster_policy_operator_valid(p_operator, p_reason);
  if p_principal is null then raise exception 'roster_policy_invalid' using errcode = '22023'; end if;
  perform 1 from atum.principals p
    where p.id = p_principal and p.kind = 'human' and p.state = 'active';
  if not found then raise exception 'roster_policy_denied' using errcode = '42501'; end if;
  v_to := jsonb_build_object('principal', p_principal);
  perform atum_private.roster_policy_request_lock(p_operator, p_request);
  select * into v_event from atum_private.roster_policy_events e
    where e.operator = p_operator and e.request = p_request;
  if found then
    if v_event.action <> 'audience_assigned' or v_event.to_value is distinct from v_to then
      perform atum_private.roster_policy_request_conflict();
    end if;
    return jsonb_build_object('principal', p_principal, 'audience', 'internal',
      'generation', v_event.generation, 'replayed', true);
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.roster_policy.audience:' || p_principal::text, 0));
  select * into v_assignment from atum_private.roster_audience_assignments a
    where a.principal = p_principal for update;
  if v_assignment.principal is not null then
    v_generation := v_assignment.generation;
  else
    select coalesce(max(e.generation), 0) + 1 into v_generation
      from atum_private.roster_policy_events e
      where e.action = 'audience_assigned' and e.to_value->>'principal' = p_principal::text;
  end if;
  insert into atum_private.roster_audience_assignments (principal, audience, generation, reason, assigned_by)
    values (p_principal, 'internal', v_generation, p_reason, p_operator)
    on conflict (principal) do update
      set generation = excluded.generation, reason = excluded.reason,
        assigned_by = excluded.assigned_by, assigned_at = now();
  insert into atum_private.roster_policy_events (operator, request, action, audience, to_value, generation, reason)
    values (p_operator, p_request, 'audience_assigned', 'internal', v_to, v_generation, p_reason);
  return jsonb_build_object('principal', p_principal, 'audience', 'internal',
    'generation', v_generation, 'replayed', false);
end $$;

create function atum.roster_audience_clear(
  p_operator text, p_request uuid, p_principal uuid, p_reason text)
returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_event atum_private.roster_policy_events;
  v_assignment atum_private.roster_audience_assignments;
  v_generation bigint;
begin
  perform atum_private.roster_policy_operator_valid(p_operator, p_reason);
  if p_principal is null then raise exception 'roster_policy_invalid' using errcode = '22023'; end if;
  perform atum_private.roster_policy_request_lock(p_operator, p_request);
  select * into v_event from atum_private.roster_policy_events e
    where e.operator = p_operator and e.request = p_request;
  if found then
    if v_event.action <> 'audience_cleared'
      or v_event.to_value is distinct from jsonb_build_object('principal', p_principal) then
      perform atum_private.roster_policy_request_conflict();
    end if;
    return jsonb_build_object('principal', p_principal, 'cleared', true,
      'generation', v_event.generation, 'replayed', true);
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.roster_policy.audience:' || p_principal::text, 0));
  select * into v_assignment from atum_private.roster_audience_assignments a
    where a.principal = p_principal for update;
  v_generation := coalesce(v_assignment.generation, 0);
  delete from atum_private.roster_audience_assignments a where a.principal = p_principal;
  insert into atum_private.roster_policy_events (operator, request, action, audience, to_value, generation, reason)
    values (p_operator, p_request, 'audience_cleared', 'internal',
      jsonb_build_object('principal', p_principal), v_generation, p_reason);
  return jsonb_build_object('principal', p_principal, 'cleared', true,
    'generation', v_generation, 'replayed', false);
end $$;

-- ── Read-only operator plans ───────────────────────────────────────────────────────────

create function atum.roster_policy_plan(p_entry_kind text, p_entry_id text)
returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum_private.roster_policy_valid(p_entry_kind, p_entry_id, 'public', true, 0, 'available');
  return jsonb_build_object('entry_kind', p_entry_kind, 'entry_id', p_entry_id,
    'rows', coalesce((
      select jsonb_agg(jsonb_build_object('audience', p.audience,
          'roster_default', p.roster_default, 'roster_order', p.roster_order,
          'roster_state', p.roster_state, 'generation', p.generation,
          'reason', p.reason, 'updated_by', p.updated_by, 'updated_at', p.updated_at)
        order by p.audience)
      from atum_private.roster_policy p
      where p.entry_kind = p_entry_kind and p.entry_id = p_entry_id), '[]'::jsonb));
end $$;

create function atum.roster_audience_plan(p_principal uuid)
returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_exists boolean := false;
  v_kind text;
  v_state text;
  v_audience text;
  v_generation bigint := 0;
  v_assigned_by text;
  v_reason text;
  v_assigned_at timestamptz;
begin
  if p_principal is null then raise exception 'roster_policy_invalid' using errcode = '22023'; end if;
  select true, p.kind, p.state into v_exists, v_kind, v_state from atum.principals p where p.id = p_principal;
  select 'internal', a.generation, a.assigned_by, a.reason, a.assigned_at
    into v_audience, v_generation, v_assigned_by, v_reason, v_assigned_at
    from atum_private.roster_audience_assignments a where a.principal = p_principal;
  -- After a clear, the last assignment generation keeps re-assignment request IDs
  -- distinct from the original assignment instead of replaying it.
  if v_audience is null then
    select max(e.generation) into v_generation
      from atum_private.roster_policy_events e
      where e.action = 'audience_assigned' and e.to_value->>'principal' = p_principal::text;
  end if;
  return jsonb_build_object('principal', p_principal,
    'exists', coalesce(v_exists, false), 'kind', v_kind, 'state', v_state,
    'audience', coalesce(v_audience, 'public'),
    'generation', coalesce(v_generation, 0),
    'assigned_by', v_assigned_by, 'reason', v_reason, 'assigned_at', v_assigned_at);
end $$;

-- ── Effective owner-scoped read ────────────────────────────────────────────────────────
-- One closed answer per authenticated owner. It names the resolved audience only
-- to the platform; the shell never forwards it to a client.

create function atum_private.roster_audience(p_principal uuid)
returns text
language sql stable set search_path = pg_catalog, pg_temp as $$
  select case when exists (
    select 1 from atum_private.roster_audience_assignments a where a.principal = p_principal
  ) then 'internal' else 'public' end
$$;

create function atum.roster_policy_effective(p_owner uuid)
returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_audience text;
  v_entries jsonb;
begin
  if p_owner is null then raise exception 'roster_policy_invalid' using errcode = '22023'; end if;
  perform 1 from atum.principals p
    where p.id = p_owner and p.kind = 'human' and p.state = 'active';
  if not found then raise exception 'roster_policy_denied' using errcode = '42501'; end if;
  v_audience := atum_private.roster_audience(p_owner);
  select coalesce(jsonb_agg(jsonb_build_object('entry_kind', p.entry_kind, 'entry_id', p.entry_id,
      'roster_default', p.roster_default, 'roster_order', p.roster_order,
      'roster_state', p.roster_state) order by p.entry_kind, p.entry_id), '[]'::jsonb)
    into v_entries
    from atum_private.roster_policy p where p.audience = v_audience;
  return jsonb_build_object('audience', v_audience, 'entries', v_entries);
end $$;

-- ── Official-account projection ────────────────────────────────────────────────────────
-- The Founder row gains effective roster presentation. Identity, tier, role,
-- handle and the `founder` wrapper are unchanged; no email/principal/MAS user
-- enters the answer. Non-founder rows carry no roster fields.

create or replace function atum.official_accounts(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  verdict record;
  v_accounts jsonb;
  v_founder text;
  v_audience text;
  v_founder_roster jsonb;
begin
  if p_owner is null then raise exception 'account_verification_invalid' using errcode = '22023'; end if;
  perform 1 from atum.principals where id = p_owner and state = 'active';
  if not found then raise exception 'account_verification_denied' using errcode = '42501'; end if;
  select * into verdict from atum.check_rate_limit('official-accounts-3600:' || p_owner::text, 120, 3600);
  if not verdict.allowed then
    raise exception 'official_accounts_rate_limited' using errcode = 'PT429', detail = verdict.retry_after_seconds::text;
  end if;
  v_audience := atum_private.roster_audience(p_owner);
  select jsonb_build_object('roster_default', p.roster_default, 'roster_order', p.roster_order,
      'roster_state', p.roster_state)
    into v_founder_roster
    from atum_private.roster_policy p
    where p.entry_kind = 'official_account' and p.entry_id = 'founder' and p.audience = v_audience;
  v_founder_roster := coalesce(v_founder_roster,
    jsonb_build_object('roster_default', true, 'roster_order', 0, 'roster_state', 'available'));
  with listed as (
    select u.matrix_user, v.tier, v.role,
      (select a.handle from atum_private.aliases a where a.principal = v.principal and a.state = 'assigned') as handle,
      case v.tier when 'official' then 0 else 1 end as tier_order
    from atum_private.account_verifications v
    join atum.principals p on p.id = v.principal and p.kind = 'human' and p.state = 'active'
    join atum_private.human_matrix_users u on u.principal = v.principal
    join atum.principal_identities i on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
  ), shown as (
    (select * from listed where role = 'founder')
    union all
    (select * from listed where role is null
      order by tier_order, matrix_user collate "C"
      limit 64 - (select count(*) from listed where role = 'founder'))
  )
  select coalesce(jsonb_agg(
      jsonb_build_object('user_id', matrix_user, 'tier', tier, 'role', role, 'handle', handle)
      || case when role = 'founder' then v_founder_roster else '{}'::jsonb end
      order by tier_order, matrix_user collate "C"), '[]'::jsonb),
    max(matrix_user) filter (where role = 'founder')
    into v_accounts, v_founder from shown;
  return jsonb_build_object('founder', case when v_founder is null then null else jsonb_build_object('user_id', v_founder) end,
    'accounts', v_accounts);
end $$;

-- ── No seeded presentation ──────────────────────────────────────────────────────────────
-- Deliberately empty. The four placeholders (VNeID, VssID, eTax Mobile, Thật
-- Space) become visible only through explicit operator rows written at rollout;
-- a missing row is the reviewed registration/base fallback, never an automatic
-- coming-soon or default entry.

revoke all on function atum_private.roster_policy_valid(text, text, text, boolean, integer, text),
  atum_private.roster_policy_operator_valid(text, text),
  atum_private.roster_policy_request_lock(text, uuid),
  atum_private.roster_policy_entry_lock(text, text, text),
  atum_private.roster_policy_request_conflict(),
  atum_private.roster_audience(uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum.roster_policy_set(text, uuid, text, text, text, boolean, integer, text, text),
  atum.roster_policy_clear(text, uuid, text, text, text, text),
  atum.roster_audience_assign(text, uuid, uuid, text),
  atum.roster_audience_clear(text, uuid, uuid, text),
  atum.roster_policy_plan(text, text),
  atum.roster_audience_plan(uuid),
  atum.roster_policy_effective(uuid)
  from public, anon, authenticated;
grant execute on function atum.roster_policy_set(text, uuid, text, text, text, boolean, integer, text, text),
  atum.roster_policy_clear(text, uuid, text, text, text, text),
  atum.roster_audience_assign(text, uuid, uuid, text),
  atum.roster_audience_clear(text, uuid, uuid, text),
  atum.roster_policy_plan(text, text),
  atum.roster_audience_plan(uuid),
  atum.roster_policy_effective(uuid)
  to service_role;

commit;
