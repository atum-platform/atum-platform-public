-- Official accounts and the Founder (public launch G2-09·ID; ID review F1 to F4,
-- docs/reviews/2026-09-29-id-provider-founder-g2-00g.md; the owner's decisions of 2026-09-29
-- and 2026-10-05). Contract: spec/official-accounts/v1/README.md.
--
-- Which accounts Atum vouches for, and which one is the Founder. A person's tier is official
-- (an account Atum runs: the Founder, later Support) or verified (later: one Atum has verified
-- but does not run); everyone else is unverified and not listed. At most one account holds
-- the founder role, and it is official: every desktop creates a Founder chat with it. The
-- desktop draws its mark only for the accounts official_accounts lists, never from a display
-- name, handle, room name or avatar. Apps keep their own tier, atum.apps.verification_tier
-- (0012), which the app catalog serves.
--
-- Accounts are keyed by principal. The Matrix ID is joined at read time from 0177's
-- human_matrix_users through the person's own identity row, so a suspended person, or one
-- whose Matrix ID is not recorded, is not listed, and a Founder in either state is not named.
-- Handles come from the alias directory: the Founder's handle founder is assigned by 0154's
-- atum.alias_operator_assign(..., p_exception => true), never here.
--
-- Tables (atum_private, reached only through the functions below):
--   account_verifications        one row per vouched-for person: tier, role, generation
--   account_verification_events  the append-only audit of every accepted operator request,
--                                idempotent per operator and request
-- Functions (atum, service_role only):
--   account_verification_set     an operator sets a person's tier and role
--   account_verification_clear   an operator takes a person off the list (the kill switch)
--   account_verification_plan    read-only: what scripts/matrix-authority/official-account.mjs
--                                shows before it changes anything
--   official_accounts            a signed-in owner's read: GET /api/matrix/v1/official-accounts
-- It changes no existing table or function. /me, alias_lookup and alias_directory_lookup keep
-- their exact shapes: installed 0.18.1 desktops parse them with exact key sets.
-- Rollback: supabase/rollbacks/0187_account_verification.down.sql.
--
-- Functions name pg_temp last; an empty search_path still searches the caller's temporary
-- schema first for type names (0142 explains).
begin;

create table atum_private.account_verifications (
  principal uuid primary key references atum.principals (id) on delete restrict,
  tier text not null check (tier in ('official', 'verified')),
  role text check (role in ('founder')),
  generation bigint not null check (generation >= 1),
  updated_at timestamptz not null default now(),
  -- The Founder is an account Atum runs.
  check (role is null or tier = 'official')
);
create unique index account_verifications_one_per_role on atum_private.account_verifications (role)
  where role is not null;

create table atum_private.account_verification_events (
  id bigint generated always as identity primary key,
  principal uuid not null references atum.principals (id) on delete restrict,
  matrix_user text not null check (length(matrix_user) <= 1024),
  action text not null check (action in ('set', 'clear')),
  from_tier text check (from_tier in ('official', 'verified')),
  from_role text check (from_role in ('founder')),
  to_tier text check (to_tier in ('official', 'verified')),
  to_role text check (to_role in ('founder')),
  -- The account's generation after the request: unchanged when it changed nothing.
  generation bigint not null check (generation >= 0),
  operator text not null check (operator ~ '^[A-Za-z0-9._@:+-]{1,128}$' and operator not like 'migration:%'),
  request uuid not null,
  reason text not null check (length(reason) between 1 and 500),
  created_at timestamptz not null default now(),
  check ((action = 'set') = (to_tier is not null)),
  check (to_role is null or to_tier = 'official'),
  unique (operator, request)
);
create index account_verification_events_principal on atum_private.account_verification_events (principal, id);

-- The audit is append-only.
create function atum_private.account_verification_guard() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  raise exception 'account_verification_history_is_permanent' using errcode = '42501';
end $$;
create trigger account_verification_events_append_only before update or delete on atum_private.account_verification_events
  for each row execute function atum_private.account_verification_guard();

alter table atum_private.account_verifications enable row level security;
alter table atum_private.account_verification_events enable row level security;
revoke all on atum_private.account_verifications, atum_private.account_verification_events
  from public, anon, authenticated, service_role;

-- ── Shared steps ───────────────────────────────────────────────────────────────────────
-- An operator change names its operator (0154's grammar), a reason and a request ID.
create function atum_private.account_verification_valid(p_operator text, p_matrix_user text, p_reason text,
  p_request uuid) returns void
language plpgsql immutable set search_path = pg_catalog, pg_temp as $$
begin
  if p_operator is null or p_operator !~ '^[A-Za-z0-9._@:+-]{1,128}$' or p_operator like 'migration:%'
    or p_request is null or p_reason is null or length(p_reason) not between 1 and 500
    or p_matrix_user is null or length(p_matrix_user) > 1024
    or p_matrix_user !~ '^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$' then
    raise exception 'account_verification_invalid' using errcode = '22023';
  end if;
end $$;

-- The person whose recorded Matrix ID this is (0177), through their own identity row, in any
-- state; null when no person has it recorded. Agents and companies never have one there.
create function atum_private.account_verification_person(p_matrix_user text) returns uuid
language sql stable set search_path = pg_catalog, pg_temp as $$
  select u.principal from atum_private.human_matrix_users u
    join atum.principal_identities i on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
    join atum.principals p on p.id = u.principal and p.kind = 'human'
    where u.matrix_user = p_matrix_user
$$;

-- Taken first by every change: two calls with one operator's request ID serialize, so the
-- second replays or conflicts (PT409) and never meets the unique index.
create function atum_private.account_verification_request_lock(p_operator text, p_request uuid) returns void
language sql set search_path = pg_catalog, pg_temp as $$
  select pg_advisory_xact_lock(hashtextextended('account-verification-request:' || p_operator || ':' || p_request::text, 187))
$$;

-- Then the person: every change to one account serializes here, a row or not.
create function atum_private.account_verification_principal_lock(p_principal uuid) returns void
language sql set search_path = pg_catalog, pg_temp as $$
  select pg_advisory_xact_lock(hashtextextended('account-verification-principal:' || p_principal::text, 187))
$$;

-- A request already accepted answers what it answered then; the same request ID for a
-- different change is a conflict.
create function atum_private.account_verification_replay(p_operator text, p_request uuid, p_action text,
  p_principal uuid, p_tier text, p_role text) returns jsonb
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare e atum_private.account_verification_events;
begin
  select * into e from atum_private.account_verification_events where operator = p_operator and request = p_request;
  if not found then return null; end if;
  if e.action <> p_action or e.principal <> p_principal or e.to_tier is distinct from p_tier
    or e.to_role is distinct from p_role then
    raise exception 'account_verification_request_conflict' using errcode = 'PT409';
  end if;
  return jsonb_build_object('principal', e.principal, 'tier', e.to_tier, 'role', e.to_role,
    'generation', e.generation, 'replayed', true);
end $$;

-- Generations only increase, across clears too (a cleared account has no row).
create function atum_private.account_verification_next_generation(p_principal uuid) returns bigint
language sql stable set search_path = pg_catalog, pg_temp as $$
  select greatest(
    coalesce((select generation from atum_private.account_verifications where principal = p_principal), 0),
    coalesce((select max(generation) from atum_private.account_verification_events where principal = p_principal), 0)) + 1
$$;

-- ── Operator changes ───────────────────────────────────────────────────────────────────
-- Sets an active person's tier and role. Only a person with a recorded Matrix ID: agents,
-- companies, unknown IDs and suspended people are denied. The same tier and role again
-- changes nothing (the request is still recorded, so it replays).
create function atum.account_verification_set(p_operator text, p_matrix_user text, p_tier text, p_role text,
  p_reason text, p_request uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_principal uuid;
  v_replay jsonb;
  v_generation bigint;
  v atum_private.account_verifications;
begin
  perform atum_private.account_verification_valid(p_operator, p_matrix_user, p_reason, p_request);
  if p_tier is null or p_tier not in ('official', 'verified') or (p_role is not null and p_role <> 'founder')
    or (p_role = 'founder' and p_tier <> 'official') then
    raise exception 'account_verification_invalid' using errcode = '22023';
  end if;
  perform atum_private.account_verification_request_lock(p_operator, p_request);
  v_principal := atum_private.account_verification_person(p_matrix_user);
  perform 1 from atum.principals where id = v_principal and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'account_verification_denied' using errcode = '42501'; end if;
  perform atum_private.account_verification_principal_lock(v_principal);
  v_replay := atum_private.account_verification_replay(p_operator, p_request, 'set', v_principal, p_tier, p_role);
  if v_replay is not null then return v_replay; end if;
  if p_role is not null then
    perform pg_advisory_xact_lock(hashtextextended('account-verification-role:' || p_role, 187));
    if exists (select 1 from atum_private.account_verifications where role = p_role and principal <> v_principal) then
      raise exception 'account_verification_role_taken' using errcode = 'PT409';
    end if;
  end if;
  select * into v from atum_private.account_verifications where principal = v_principal for update;
  if found and v.tier = p_tier and v.role is not distinct from p_role then
    v_generation := v.generation;
  else
    v_generation := atum_private.account_verification_next_generation(v_principal);
    begin
      insert into atum_private.account_verifications (principal, tier, role, generation)
        values (v_principal, p_tier, p_role, v_generation)
        on conflict (principal) do update set tier = excluded.tier, role = excluded.role,
          generation = excluded.generation, updated_at = now();
    exception when unique_violation then
      -- The role lock serializes holders; anything left is the same refusal.
      raise exception 'account_verification_role_taken' using errcode = 'PT409';
    end;
  end if;
  insert into atum_private.account_verification_events (principal, matrix_user, action, from_tier, from_role, to_tier,
      to_role, generation, operator, request, reason)
    values (v_principal, p_matrix_user, 'set', v.tier, v.role, p_tier, p_role, v_generation, p_operator, p_request,
      p_reason);
  return jsonb_build_object('principal', v_principal, 'tier', p_tier, 'role', p_role, 'generation', v_generation);
end $$;

-- Takes a person off the list, whatever their state now (a suspended Founder can be cleared).
-- Desktops stop drawing the mark and the Founder at their next read. Clearing an account that
-- is not listed changes nothing (the request is still recorded, so it replays).
create function atum.account_verification_clear(p_operator text, p_matrix_user text, p_reason text, p_request uuid)
returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_principal uuid;
  v_replay jsonb;
  v_generation bigint;
  v atum_private.account_verifications;
begin
  perform atum_private.account_verification_valid(p_operator, p_matrix_user, p_reason, p_request);
  perform atum_private.account_verification_request_lock(p_operator, p_request);
  v_principal := atum_private.account_verification_person(p_matrix_user);
  if v_principal is null then raise exception 'account_verification_denied' using errcode = '42501'; end if;
  perform atum_private.account_verification_principal_lock(v_principal);
  v_replay := atum_private.account_verification_replay(p_operator, p_request, 'clear', v_principal, null, null);
  if v_replay is not null then return v_replay; end if;
  select * into v from atum_private.account_verifications where principal = v_principal for update;
  if found then
    v_generation := atum_private.account_verification_next_generation(v_principal);
    delete from atum_private.account_verifications where principal = v_principal;
  else
    v_generation := atum_private.account_verification_next_generation(v_principal) - 1;
  end if;
  insert into atum_private.account_verification_events (principal, matrix_user, action, from_tier, from_role,
      generation, operator, request, reason)
    values (v_principal, p_matrix_user, 'clear', v.tier, v.role, v_generation, p_operator, p_request, p_reason);
  return jsonb_build_object('principal', v_principal, 'tier', null, 'role', null, 'generation', v_generation);
end $$;

-- What a change would do, for the operator command's dry run: the person behind a Matrix ID,
-- their tier, role and generation, who holds the founder role, and the handle's directory
-- state with the generation 0154's assignment expects. It changes nothing.
create function atum.account_verification_plan(p_matrix_user text, p_handle text) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_principal uuid := atum_private.account_verification_person(p_matrix_user);
  h text;
  p atum.principals;
  v atum_private.account_verifications;
  a atum_private.aliases;
  v_founder uuid;
  v_handle jsonb;
begin
  if p_matrix_user is null or length(p_matrix_user) > 1024
    or p_matrix_user !~ '^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$' then
    raise exception 'account_verification_invalid' using errcode = '22023';
  end if;
  if p_handle is not null then
    h := atum_private.alias_normalize(p_handle);
    if h is null then raise exception 'account_verification_invalid' using errcode = '22023'; end if;
    select * into a from atum_private.aliases where handle = h;
    v_handle := jsonb_build_object('handle', h, 'state', coalesce(a.state, 'none'), 'generation', coalesce(a.generation, 0),
      'holder', case when a.principal is null then null when a.principal = v_principal then 'self' else 'other' end,
      'reserved', atum_private.alias_reserved_root(h, atum_private.alias_policy_version()) is not null);
  end if;
  select * into p from atum.principals where id = v_principal;
  select * into v from atum_private.account_verifications where principal = v_principal;
  select principal into v_founder from atum_private.account_verifications where role = 'founder';
  return jsonb_build_object('matrix_user', p_matrix_user, 'principal', v_principal,
    'active', coalesce(p.state = 'active', false), 'tier', v.tier, 'role', v.role,
    'generation', coalesce(atum_private.account_verification_next_generation(v_principal) - 1, 0),
    'founder', case when v_founder is null then null when v_founder = v_principal then 'self' else 'other' end,
    'current_handle', (select handle from atum_private.aliases where principal = v_principal and state = 'assigned'),
    'handle', v_handle);
end $$;

-- ── The read ───────────────────────────────────────────────────────────────────────────
-- A signed-in owner's answer: every listed person who is active and has a recorded Matrix
-- ID, at most 64 (the Founder always among them), ordered by tier then Matrix ID, with
-- their assigned handle. 120 reads an hour per owner, on atum.check_rate_limit (0008, 0023)
-- as 0150's and 0177's owner bounds are: a refusal is SQLSTATE PT429 with the seconds to wait
-- in DETAIL, changes nothing (its transaction rolls back, the count included) and reveals
-- nothing. Never a principal, an email, a MAS user or an issuer.
create function atum.official_accounts(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  verdict record;
  v_accounts jsonb;
  v_founder text;
begin
  if p_owner is null then raise exception 'account_verification_invalid' using errcode = '22023'; end if;
  perform 1 from atum.principals where id = p_owner and state = 'active';
  if not found then raise exception 'account_verification_denied' using errcode = '42501'; end if;
  select * into verdict from atum.check_rate_limit('official-accounts-3600:' || p_owner::text, 120, 3600);
  if not verdict.allowed then
    raise exception 'official_accounts_rate_limited' using errcode = 'PT429', detail = verdict.retry_after_seconds::text;
  end if;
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
  select coalesce(jsonb_agg(jsonb_build_object('user_id', matrix_user, 'tier', tier, 'role', role, 'handle', handle)
      order by tier_order, matrix_user collate "C"), '[]'::jsonb),
    max(matrix_user) filter (where role = 'founder')
    into v_accounts, v_founder from shown;
  return jsonb_build_object('founder', case when v_founder is null then null else jsonb_build_object('user_id', v_founder) end,
    'accounts', v_accounts);
end $$;

revoke all on function atum_private.account_verification_guard(),
  atum_private.account_verification_valid(text, text, text, uuid), atum_private.account_verification_person(text),
  atum_private.account_verification_request_lock(text, uuid), atum_private.account_verification_principal_lock(uuid),
  atum_private.account_verification_replay(text, uuid, text, uuid, text, text),
  atum_private.account_verification_next_generation(uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum.account_verification_set(text, text, text, text, text, uuid),
  atum.account_verification_clear(text, text, text, uuid), atum.account_verification_plan(text, text),
  atum.official_accounts(uuid)
  from public, anon, authenticated;
grant execute on function atum.account_verification_set(text, text, text, text, text, uuid),
  atum.account_verification_clear(text, text, text, uuid), atum.account_verification_plan(text, text),
  atum.official_accounts(uuid)
  to service_role;

commit;
