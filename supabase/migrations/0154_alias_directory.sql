-- The canonical alias directory (public launch G4-18a and G4-18e, stream ID), beside
-- atum.principals: public handles are changeable aliases over permanent principals and
-- Matrix IDs (the identity amendment, atum-platform feat/public-ready-launch
-- docs/plans/2026-09-28-launch-onboarding-and-identities.md section 4; owner decision O5).
--
-- It is not the legacy atum.handles (auth.users-keyed, left untouched) and nothing writes
-- both. Alias text never becomes a MAS username: MAS localparts are user-<32 hex> for
-- people (deploy/chat/signup.py) and agent-<20 hex> for agents, and the alias grammar
-- below has no hyphen, so no alias can equal one.
--
-- Tables (atum_private, reached only through the functions below):
--   alias_policy_versions   naming-policy versions; claims wait for the owner's approval
--   alias_reserved_roots    the version's root families (service, public figures and
--                           places, religious and official-office roots) and their
--                           curated spelling variants
--   aliases                 one row per handle ever held: state, target principal,
--                           holder, a generation that only increases, policy version.
--                           Rows are permanent tombstones; at most one assigned handle
--                           per principal
--   alias_events            the append-only audit of every change, idempotent per
--                           actor and request
--   alias_policy_exceptions exact, audited operator exceptions to the root families
-- Functions (atum, service_role only):
--   alias_check, alias_lookup, alias_of                          reads
--   alias_claim                                                  a person, for themselves
--                                                                or one of their agents
--   alias_operator_reserve, _hold, _assign, _quarantine, _release   operator operations
--   alias_policy_approve                                         the owner's approval
-- It changes no existing table or function. Renames with their 30-day rules (G4-18b)
-- and safe resolution for links (G4-18c) build on this; a principal's second handle is
-- refused until then. Rollback: supabase/rollbacks/0154_alias_directory.down.sql.
--
-- Functions name pg_temp last; an empty search_path still searches the caller's
-- temporary schema first for type names (0142 explains).

-- ── Naming policy (G4-18e) ─────────────────────────────────────────────────────────────
create table atum_private.alias_policy_versions (
  version int primary key check (version >= 1),
  approved_at timestamptz,
  approved_by text check (approved_by ~ '^[A-Za-z0-9._@:+-]{1,128}$'),
  created_at timestamptz not null default now(),
  check ((approved_at is null) = (approved_by is null))
);

create table atum_private.alias_reserved_roots (
  policy_version int not null references atum_private.alias_policy_versions (version),
  root text not null check (root ~ '^[a-z][a-z0-9]{2,31}$'),
  category text not null check (category in ('service', 'public_figure', 'place', 'religious', 'official_office')),
  variants text[] not null default '{}' check (array_position(variants, null) is null),
  reason text not null check (length(reason) between 1 and 200),
  primary key (policy_version, root)
);

insert into atum_private.alias_policy_versions (version) values (1);
insert into atum_private.alias_reserved_roots (policy_version, root, category, reason, variants)
select 1, root, category, reason, variants from (values
  -- Atum's own service names: the amendment's eleven and G4-18e's team, staff, moderator.
  ('atum', 'service', 'the product', '{}'::text[]), ('founder', 'service', 'the Founder account (O7)', '{}'),
  ('support', 'service', 'support', '{}'), ('admin', 'service', 'administration', '{}'),
  ('administrator', 'service', 'administration', '{}'), ('security', 'service', 'security', '{}'),
  ('help', 'service', 'support', '{}'), ('billing', 'service', 'payments', '{}'),
  ('payments', 'service', 'payments', '{}'), ('official', 'service', 'official status', '{}'),
  ('system', 'service', 'system messages', '{}'), ('team', 'service', 'the team', '{}'),
  ('staff', 'service', 'the team', '{}'), ('moderator', 'service', 'moderation', '{}'),
  -- Public figures and places.
  ('hochiminh', 'public_figure', 'public figure', '{}'), ('tolam', 'public_figure', 'public figure', '{}'),
  ('trump', 'public_figure', 'public figure', '{}'), ('hanoi', 'place', 'place', '{}'),
  ('danang', 'place', 'place', '{}'),
  -- Religious roots: a bounded v1 proposal of twelve, applied alike across traditions.
  ('buddhism', 'religious', 'religion', '{}'), ('christianity', 'religious', 'religion', '{chirstianity}'),
  ('islam', 'religious', 'religion', '{}'), ('hinduism', 'religious', 'religion', '{}'),
  ('judaism', 'religious', 'religion', '{}'), ('sikhism', 'religious', 'religion', '{}'),
  ('jainism', 'religious', 'religion', '{}'), ('taoism', 'religious', 'religion', '{}'),
  ('shinto', 'religious', 'religion', '{}'), ('bahai', 'religious', 'religion', '{}'),
  ('caodai', 'religious', 'religion', '{}'), ('hoahao', 'religious', 'religion', '{}'),
  -- Official offices: a bounded v1 proposal of eight.
  ('government', 'official_office', 'official office', '{}'), ('president', 'official_office', 'official office', '{}'),
  ('primeminister', 'official_office', 'official office', '{}'), ('parliament', 'official_office', 'official office', '{}'),
  ('ministry', 'official_office', 'official office', '{}'), ('police', 'official_office', 'official office', '{}'),
  ('embassy', 'official_office', 'official office', '{}'), ('consulate', 'official_office', 'official office', '{}')
) as seed (root, category, reason, variants);

-- Handles: lowercase ASCII, a letter first, 3 to 32 characters. A leading @ and upper
-- case are accepted and folded; a dot, hyphen or anything else is refused, never mapped.
create function atum_private.alias_normalize(p_handle text) returns text
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select case when p_handle is null then null
    when lower(regexp_replace(p_handle, '^@', '')) ~ '^[a-z][a-z0-9_]{2,31}$'
      then lower(regexp_replace(p_handle, '^@', '')) end
$$;

-- Deterministic, bounded matching (no open-ended substring bans): the name with any
-- _bot suffix removed; then without one known prefix and without up to two known
-- suffixes (a plural s, or a number of up to four digits, among them); underscores
-- ignored. A root or a curated
-- variant equal to any of these forms reserves the name, so christianity_bot and
-- official_atum_vn are reserved while christian is not. Bounded on purpose: a number of
-- more than eight digits, spelling tricks and look-alikes are left to reports, review and
-- later policy versions, not to an open-ended pattern.
create function atum_private.alias_reserved_root(p_handle text, p_version int) returns text
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare
  prefixes constant text := '^(the|real|official|iam|im|its|team|hi)_?';
  suffixes constant text := '_?(official|team|support|help|hq|vn|vietnam|app|admin|staff|real|s|[0-9]{1,4})$';
  base text := regexp_replace(p_handle, '_bot$', '');
  forms text[] := array[base];
  f text;
  stripped text;
  hit text;
begin
  stripped := regexp_replace(base, prefixes, '');
  if stripped <> base and stripped <> '' then forms := forms || stripped; end if;
  foreach f in array forms loop
    stripped := regexp_replace(f, suffixes, '');
    if stripped <> f and stripped <> '' then
      forms := forms || stripped;
      if regexp_replace(stripped, suffixes, '') not in (stripped, '') then
        forms := forms || regexp_replace(stripped, suffixes, '');
      end if;
    end if;
  end loop;
  select r.root into hit from atum_private.alias_reserved_roots r
    where r.policy_version = p_version
      and exists (select 1 from unnest(forms) form
        where replace(form, '_', '') = r.root or replace(form, '_', '') = any (r.variants))
    order by r.root limit 1;
  return hit;
end $$;

-- Why a name cannot go to a principal of this kind, or null. Bots (agents and app
-- proxies) end in _bot; people and organizations never do.
create function atum_private.alias_refusal(p_handle text, p_kind text, p_version int, p_exception boolean)
returns text language plpgsql stable set search_path = pg_catalog, pg_temp as $$
begin
  if p_handle is null or p_kind not in ('human', 'agent', 'app', 'organization') then return 'alias_invalid'; end if;
  if p_kind in ('agent', 'app') and p_handle !~ '_bot$' then return 'alias_bot_suffix_required'; end if;
  if p_kind in ('human', 'organization') and p_handle ~ '_bot$' then return 'alias_bot_suffix_reserved'; end if;
  if not p_exception and atum_private.alias_reserved_root(p_handle, p_version) is not null then return 'alias_reserved'; end if;
  return null;
end $$;

-- ── The directory (G4-18a) ─────────────────────────────────────────────────────────────
create table atum_private.aliases (
  handle text primary key check (atum_private.alias_normalize(handle) = handle),
  state text not null check (state in ('available', 'reserved', 'held_unassigned', 'assigned', 'quarantined')),
  principal uuid references atum.principals (id) on delete restrict,
  holder uuid references atum.principals (id) on delete restrict,
  generation bigint not null default 0 check (generation >= 0),
  policy_version int not null references atum_private.alias_policy_versions (version),
  updated_at timestamptz not null default now(),
  check ((state = 'assigned') = (principal is not null)),
  check ((state = 'held_unassigned') = (holder is not null)),
  check (state <> 'assigned' or generation >= 1)
);
create unique index aliases_one_primary_per_principal on atum_private.aliases (principal) where state = 'assigned';

create table atum_private.alias_events (
  id bigint generated always as identity primary key,
  handle text not null references atum_private.aliases (handle),
  action text not null check (action in ('claim', 'reserve', 'hold', 'assign', 'quarantine', 'release')),
  from_state text,
  to_state text not null,
  generation bigint not null,
  principal uuid,
  previous_principal uuid,
  holder uuid,
  actor_principal uuid references atum.principals (id),
  actor_operator text check (actor_operator ~ '^[A-Za-z0-9._@:+-]{1,128}$'),
  request uuid not null,
  reason text check (length(reason) <= 500),
  policy_version int not null,
  created_at timestamptz not null default now(),
  check (num_nonnulls(actor_principal, actor_operator) = 1)
);
create unique index alias_events_principal_request on atum_private.alias_events (actor_principal, request)
  where actor_principal is not null;
create unique index alias_events_operator_request on atum_private.alias_events (actor_operator, request)
  where actor_operator is not null;
create index alias_events_handle on atum_private.alias_events (handle, id);

create table atum_private.alias_policy_exceptions (
  id bigint generated always as identity primary key,
  handle text not null references atum_private.aliases (handle),
  principal uuid not null references atum.principals (id),
  root text not null,
  purpose text not null check (length(purpose) between 1 and 500),
  operator text not null check (operator ~ '^[A-Za-z0-9._@:+-]{1,128}$'),
  policy_version int not null,
  event bigint not null unique references atum_private.alias_events (id),
  created_at timestamptz not null default now()
);

-- Tombstones are permanent, generations never go back, and the audit is append-only.
create function atum_private.alias_guard() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if tg_op = 'DELETE' or tg_table_name <> 'aliases' then
    raise exception 'alias_history_is_permanent' using errcode = '42501';
  end if;
  if new.handle <> old.handle or new.generation < old.generation then
    raise exception 'alias_history_is_permanent' using errcode = '42501';
  end if;
  return new;
end $$;
create trigger aliases_permanent before update or delete on atum_private.aliases
  for each row execute function atum_private.alias_guard();
create trigger alias_events_append_only before update or delete on atum_private.alias_events
  for each row execute function atum_private.alias_guard();
create trigger alias_policy_exceptions_append_only before update or delete on atum_private.alias_policy_exceptions
  for each row execute function atum_private.alias_guard();

alter table atum_private.alias_policy_versions enable row level security;
alter table atum_private.alias_reserved_roots enable row level security;
alter table atum_private.aliases enable row level security;
alter table atum_private.alias_events enable row level security;
alter table atum_private.alias_policy_exceptions enable row level security;
revoke all on atum_private.alias_policy_versions, atum_private.alias_reserved_roots, atum_private.aliases,
  atum_private.alias_events, atum_private.alias_policy_exceptions from public, anon, authenticated, service_role;

-- The owner's three bot names are held from the start, so no one else can take them
-- before G4-18f binds them to the owner. Only these exact names: the spiritual,
-- therapist and analyst families stay open.
insert into atum_private.aliases (handle, state, policy_version)
  values ('spiritual_bot', 'reserved', 1), ('therapist_bot', 'reserved', 1), ('analyst_bot', 'reserved', 1);
insert into atum_private.alias_events (handle, action, from_state, to_state, generation, actor_operator, request,
    reason, policy_version)
  values ('spiritual_bot', 'reserve', null, 'reserved', 0, 'migration:0154', '15400000-0000-4000-8000-000000000001',
      'held for the owner''s bot (G4-18f)', 1),
    ('therapist_bot', 'reserve', null, 'reserved', 0, 'migration:0154', '15400000-0000-4000-8000-000000000002',
      'held for the owner''s bot (G4-18f)', 1),
    ('analyst_bot', 'reserve', null, 'reserved', 0, 'migration:0154', '15400000-0000-4000-8000-000000000003',
      'held for the owner''s bot (G4-18f)', 1);

-- ── Shared steps ───────────────────────────────────────────────────────────────────────
create function atum_private.alias_policy_version() returns int
language sql stable set search_path = pg_catalog, pg_temp as $$
  select max(version) from atum_private.alias_policy_versions
$$;

create function atum_private.alias_result(a atum_private.aliases) returns jsonb
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('handle', a.handle, 'state', a.state, 'principal', a.principal,
    'generation', a.generation)
$$;

-- Taken first by every change, before any row lock: two calls with one actor's request id
-- serialize, so the second replays or conflicts (PT409) and never meets the unique index.
create function atum_private.alias_request_lock(p_actor text, p_request uuid) returns void
language sql set search_path = pg_catalog, pg_temp as $$
  select pg_advisory_xact_lock(hashtextextended('alias-request:' || p_actor || ':' || p_request::text, 154))
$$;

-- A request already applied returns what it returned then; the same request id for a
-- different change is a conflict. Serialized by the request lock above; the unique
-- (actor, request) indexes are the backstop.
create function atum_private.alias_replay(p_actor_principal uuid, p_actor_operator text, p_request uuid,
  p_action text, p_handle text, p_target uuid) returns jsonb
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare e atum_private.alias_events;
begin
  select * into e from atum_private.alias_events
    where request = p_request
      and (actor_principal = p_actor_principal or actor_operator = p_actor_operator);
  if not found then return null; end if;
  if e.action <> p_action or e.handle is distinct from p_handle
    or (p_target is not null and (case when e.action = 'hold' then e.holder else e.principal end)
      is distinct from p_target) then
    raise exception 'alias_request_conflict' using errcode = 'PT409';
  end if;
  return jsonb_build_object('handle', e.handle, 'state', e.to_state, 'principal', e.principal,
    'generation', e.generation, 'replayed', true);
end $$;

-- Lock the handle's row, creating a never-seen name as available (it only persists if
-- the change that created it commits).
create function atum_private.alias_lock(p_handle text) returns atum_private.aliases
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare a atum_private.aliases;
begin
  insert into atum_private.aliases (handle, state, policy_version)
    values (p_handle, 'available', atum_private.alias_policy_version())
    on conflict (handle) do nothing;
  select * into a from atum_private.aliases where handle = p_handle for update;
  return a;
end $$;

create function atum_private.alias_valid_operator(p_operator text, p_reason text, p_request uuid) returns void
language plpgsql immutable set search_path = pg_catalog, pg_temp as $$
begin
  if p_operator is null or p_operator !~ '^[A-Za-z0-9._@:+-]{1,128}$' or p_operator like 'migration:%'
    or p_request is null or p_reason is null or length(p_reason) not between 1 and 500 then
    raise exception 'alias_invalid' using errcode = '22023';
  end if;
end $$;

-- Whether a principal answers to a handle now: active; an agent with an active
-- assistant (a retired agent keeps its handle, unresolvable, and gets no new one); and
-- an agent's or app proxy's owner active.
create function atum_private.alias_principal_live(p atum.principals) returns boolean
language sql stable set search_path = pg_catalog, pg_temp as $$
  select p.state = 'active'
    and (p.kind <> 'agent' or exists (select 1 from atum.assistants s where s.principal = p.id and s.status = 'active'))
    and not exists (select 1 from atum.matrix_agents m join atum.principals o on o.id = m.owner
      where m.principal = p.id and o.state <> 'active')
$$;

create function atum_private.alias_target(p_target uuid) returns atum.principals
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare p atum.principals;
begin
  select * into p from atum.principals where id = p_target for share;
  if not found or not atum_private.alias_principal_live(p) then
    raise exception 'alias_denied' using errcode = '42501';
  end if;
  return p;
end $$;

-- ── Reads ──────────────────────────────────────────────────────────────────────────────
-- Advisory only: a later claim can still lose to someone else.
create function atum.alias_check(p_handle text, p_kind text) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  h text := atum_private.alias_normalize(p_handle);
  v_refusal text;
  a atum_private.aliases;
begin
  if h is null then return jsonb_build_object('handle', null, 'available', false, 'code', 'alias_invalid'); end if;
  v_refusal := atum_private.alias_refusal(h, p_kind, atum_private.alias_policy_version(), false);
  if v_refusal is null then
    select * into a from atum_private.aliases where handle = h;
    if found and a.state <> 'available' then v_refusal := 'alias_unavailable'; end if;
  end if;
  return jsonb_build_object('handle', h, 'available', v_refusal is null, 'code', v_refusal);
end $$;

-- Today's holder of a handle, for a search: never a reason, holder or earlier owner. A
-- suspended person or retired agent resolves as unavailable and keeps the handle.
create function atum.alias_lookup(p_handle text) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  h text := atum_private.alias_normalize(p_handle);
  a atum_private.aliases;
  p atum.principals;
begin
  if h is null then return jsonb_build_object('handle', null, 'state', 'invalid'); end if;
  select * into a from atum_private.aliases where handle = h;
  if not found or a.state = 'available' then
    return jsonb_build_object('handle', h, 'state',
      case when atum_private.alias_reserved_root(h, atum_private.alias_policy_version()) is null
        then 'available' else 'unavailable' end);
  end if;
  if a.state <> 'assigned' then return jsonb_build_object('handle', h, 'state', 'unavailable'); end if;
  select * into p from atum.principals where id = a.principal;
  if not atum_private.alias_principal_live(p) then
    return jsonb_build_object('handle', h, 'state', 'unavailable');
  end if;
  return jsonb_build_object('handle', h, 'state', 'assigned', 'principal', p.id, 'kind', p.kind,
    'generation', a.generation,
    'matrixUser', (select m.matrix_user from atum.matrix_agents m where m.principal = p.id));
end $$;

create function atum.alias_of(p_principal uuid) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('handle', a.handle, 'generation', a.generation)
    from atum_private.aliases a where a.principal = p_principal and a.state = 'assigned'
$$;

-- ── A person's own claim ───────────────────────────────────────────────────────────────
-- For themselves, or for one of their own active agents; the kind comes from the
-- principal, never the client. App proxies and organizations are named by an operator.
create function atum.alias_claim(p_owner uuid, p_target uuid, p_handle text, p_request uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  h text := atum_private.alias_normalize(p_handle);
  v_version int := atum_private.alias_policy_version();
  v_replay jsonb;
  v_refusal text;
  v_from text;
  v_holder uuid;
  t atum.principals;
  a atum_private.aliases;
begin
  if h is null or p_owner is null or p_target is null or p_request is null then
    raise exception 'alias_invalid' using errcode = '22023';
  end if;
  perform atum_private.alias_request_lock(p_owner::text, p_request);
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'alias_denied' using errcode = '42501'; end if;
  if (select approved_at from atum_private.alias_policy_versions where version = v_version) is null then
    raise exception 'alias_claims_closed' using errcode = '42501';
  end if;
  t := atum_private.alias_target(p_target);
  if t.kind in ('app', 'organization') or (t.kind = 'human' and t.id <> p_owner)
    or (t.kind = 'agent' and not exists (select 1 from atum.matrix_agents m
      where m.principal = t.id and m.owner = p_owner and m.app_id is null)) then
    raise exception 'alias_denied' using errcode = '42501';
  end if;
  a := atum_private.alias_lock(h);
  perform pg_advisory_xact_lock(hashtextextended('alias-principal:' || t.id::text, 154));
  v_replay := atum_private.alias_replay(p_owner, null, p_request, 'claim', h, t.id);
  if v_replay is not null then return v_replay; end if;
  v_refusal := atum_private.alias_refusal(h, t.kind, v_version, false);
  if v_refusal is not null then
    raise exception '%', v_refusal using errcode = case when v_refusal = 'alias_reserved' then 'PT409' else '22023' end;
  end if;
  if not (a.state = 'available' or (a.state = 'held_unassigned' and a.holder = p_owner)) then
    raise exception 'alias_unavailable' using errcode = 'PT409';
  end if;
  if exists (select 1 from atum_private.aliases where principal = t.id and state = 'assigned') then
    raise exception 'alias_rename_unavailable' using errcode = 'PT409';  -- renames are G4-18b
  end if;
  v_from := a.state;
  v_holder := a.holder;
  update atum_private.aliases set state = 'assigned', principal = t.id, holder = null,
      generation = generation + 1, policy_version = v_version, updated_at = now()
    where handle = h returning * into a;
  insert into atum_private.alias_events (handle, action, from_state, to_state, generation, principal,
      holder, actor_principal, request, policy_version)
    values (h, 'claim', v_from, 'assigned', a.generation, t.id, v_holder, p_owner, p_request, v_version);
  return atum_private.alias_result(a);
end $$;

-- ── Operator operations ────────────────────────────────────────────────────────────────
-- Each needs the operator's identity, a reason and a request id; each change is one
-- audit event. Assignment and release compare the expected generation.
create function atum.alias_operator_reserve(p_operator text, p_handle text, p_reason text, p_request uuid)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare h text := atum_private.alias_normalize(p_handle); a atum_private.aliases; v_replay jsonb; v_from text;
begin
  perform atum_private.alias_valid_operator(p_operator, p_reason, p_request);
  perform atum_private.alias_request_lock(p_operator, p_request);
  if h is null then raise exception 'alias_invalid' using errcode = '22023'; end if;
  a := atum_private.alias_lock(h);
  v_replay := atum_private.alias_replay(null, p_operator, p_request, 'reserve', h, null);
  if v_replay is not null then return v_replay; end if;
  if a.state <> 'available' then raise exception 'alias_unavailable' using errcode = 'PT409'; end if;
  v_from := a.state;
  update atum_private.aliases set state = 'reserved', policy_version = atum_private.alias_policy_version(),
      updated_at = now() where handle = h returning * into a;
  insert into atum_private.alias_events (handle, action, from_state, to_state, generation, actor_operator,
      request, reason, policy_version)
    values (h, 'reserve', v_from, 'reserved', a.generation, p_operator, p_request, p_reason, a.policy_version);
  return atum_private.alias_result(a);
end $$;

-- Held for one person (the owner's bots, G4-18f), who may later claim it for one of their
-- own agents. No account is created.
create function atum.alias_operator_hold(p_operator text, p_handle text, p_holder uuid, p_reason text, p_request uuid)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare h text := atum_private.alias_normalize(p_handle); a atum_private.aliases; v_replay jsonb; v_from text;
begin
  perform atum_private.alias_valid_operator(p_operator, p_reason, p_request);
  perform atum_private.alias_request_lock(p_operator, p_request);
  if h is null or p_holder is null then raise exception 'alias_invalid' using errcode = '22023'; end if;
  perform 1 from atum.principals where id = p_holder and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'alias_denied' using errcode = '42501'; end if;
  a := atum_private.alias_lock(h);
  v_replay := atum_private.alias_replay(null, p_operator, p_request, 'hold', h, p_holder);
  if v_replay is not null then return v_replay; end if;
  if a.state not in ('available', 'reserved') then raise exception 'alias_unavailable' using errcode = 'PT409'; end if;
  v_from := a.state;
  update atum_private.aliases set state = 'held_unassigned', holder = p_holder,
      policy_version = atum_private.alias_policy_version(), updated_at = now()
    where handle = h returning * into a;
  insert into atum_private.alias_events (handle, action, from_state, to_state, generation, holder,
      actor_operator, request, reason, policy_version)
    values (h, 'hold', v_from, 'held_unassigned', a.generation, p_holder, p_operator, p_request, p_reason,
      a.policy_version);
  return atum_private.alias_result(a);
end $$;

-- Explicit assignment: an official name, or a repossessed name given to someone new. An
-- assigned name must be quarantined first; a root family needs an exact, recorded
-- exception. The _bot rule has no exception.
create function atum.alias_operator_assign(p_operator text, p_handle text, p_target uuid,
  p_expected_generation bigint, p_reason text, p_exception boolean, p_request uuid)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  h text := atum_private.alias_normalize(p_handle);
  v_version int := atum_private.alias_policy_version();
  a atum_private.aliases;
  t atum.principals;
  v_replay jsonb;
  v_refusal text;
  v_root text;
  v_from text;
  v_event bigint;
begin
  perform atum_private.alias_valid_operator(p_operator, p_reason, p_request);
  perform atum_private.alias_request_lock(p_operator, p_request);
  if h is null or p_target is null or p_expected_generation is null or p_exception is null then
    raise exception 'alias_invalid' using errcode = '22023';
  end if;
  t := atum_private.alias_target(p_target);
  a := atum_private.alias_lock(h);
  perform pg_advisory_xact_lock(hashtextextended('alias-principal:' || t.id::text, 154));
  v_replay := atum_private.alias_replay(null, p_operator, p_request, 'assign', h, t.id);
  if v_replay is not null then return v_replay; end if;
  v_refusal := atum_private.alias_refusal(h, t.kind, v_version, p_exception);
  if v_refusal is not null then
    raise exception '%', v_refusal using errcode = case when v_refusal = 'alias_reserved' then 'PT409' else '22023' end;
  end if;
  if a.generation <> p_expected_generation then raise exception 'alias_generation_conflict' using errcode = 'PT409'; end if;
  if a.state = 'assigned' then raise exception 'alias_unavailable' using errcode = 'PT409'; end if;
  if exists (select 1 from atum_private.aliases where principal = t.id and state = 'assigned') then
    raise exception 'alias_rename_unavailable' using errcode = 'PT409';
  end if;
  v_root := atum_private.alias_reserved_root(h, v_version);
  if p_exception and v_root is null then raise exception 'alias_exception_unneeded' using errcode = '22023'; end if;
  v_from := a.state;
  update atum_private.aliases set state = 'assigned', principal = t.id, holder = null,
      generation = generation + 1, policy_version = v_version, updated_at = now()
    where handle = h returning * into a;
  insert into atum_private.alias_events (handle, action, from_state, to_state, generation, principal,
      actor_operator, request, reason, policy_version)
    values (h, 'assign', v_from, 'assigned', a.generation, t.id, p_operator, p_request, p_reason, v_version)
    returning id into v_event;
  if p_exception then
    insert into atum_private.alias_policy_exceptions (handle, principal, root, purpose, operator, policy_version, event)
      values (h, t.id, v_root, p_reason, p_operator, v_version, v_event);
  end if;
  return atum_private.alias_result(a);
end $$;

-- Repossession: the name leaves its holder and stays unavailable until an operator
-- assigns or releases it. The old holder cannot claim it back; their account, rooms and
-- money are untouched.
create function atum.alias_operator_quarantine(p_operator text, p_handle text, p_expected_generation bigint,
  p_reason text, p_request uuid)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare h text := atum_private.alias_normalize(p_handle); a atum_private.aliases; v_replay jsonb; v_previous uuid;
begin
  perform atum_private.alias_valid_operator(p_operator, p_reason, p_request);
  perform atum_private.alias_request_lock(p_operator, p_request);
  if h is null or p_expected_generation is null then raise exception 'alias_invalid' using errcode = '22023'; end if;
  a := atum_private.alias_lock(h);
  v_replay := atum_private.alias_replay(null, p_operator, p_request, 'quarantine', h, null);
  if v_replay is not null then return v_replay; end if;
  if a.generation <> p_expected_generation then raise exception 'alias_generation_conflict' using errcode = 'PT409'; end if;
  if a.state <> 'assigned' then raise exception 'alias_unavailable' using errcode = 'PT409'; end if;
  v_previous := a.principal;
  update atum_private.aliases set state = 'quarantined', principal = null, updated_at = now()
    where handle = h returning * into a;
  insert into atum_private.alias_events (handle, action, from_state, to_state, generation, previous_principal,
      actor_operator, request, reason, policy_version)
    values (h, 'quarantine', 'assigned', 'quarantined', a.generation, v_previous, p_operator, p_request, p_reason,
      a.policy_version);
  return atum_private.alias_result(a);
end $$;

-- Back to available, keeping the row and its generation: the next holder's generation
-- is higher than every earlier one.
create function atum.alias_operator_release(p_operator text, p_handle text, p_expected_generation bigint,
  p_reason text, p_request uuid)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare h text := atum_private.alias_normalize(p_handle); a atum_private.aliases; v_replay jsonb; v_from text;
begin
  perform atum_private.alias_valid_operator(p_operator, p_reason, p_request);
  perform atum_private.alias_request_lock(p_operator, p_request);
  if h is null or p_expected_generation is null then raise exception 'alias_invalid' using errcode = '22023'; end if;
  a := atum_private.alias_lock(h);
  v_replay := atum_private.alias_replay(null, p_operator, p_request, 'release', h, null);
  if v_replay is not null then return v_replay; end if;
  if a.generation <> p_expected_generation then raise exception 'alias_generation_conflict' using errcode = 'PT409'; end if;
  if a.state not in ('reserved', 'held_unassigned', 'quarantined') then
    raise exception 'alias_unavailable' using errcode = 'PT409';
  end if;
  v_from := a.state;
  update atum_private.aliases set state = 'available', holder = null, updated_at = now()
    where handle = h returning * into a;
  insert into atum_private.alias_events (handle, action, from_state, to_state, generation, actor_operator,
      request, reason, policy_version)
    values (h, 'release', v_from, 'available', a.generation, p_operator, p_request, p_reason, a.policy_version);
  return atum_private.alias_result(a);
end $$;

-- The owner approves a policy version before people can claim under it.
create function atum.alias_policy_approve(p_operator text, p_version int) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v atum_private.alias_policy_versions;
begin
  if p_operator is null or p_operator !~ '^[A-Za-z0-9._@:+-]{1,128}$' or p_operator like 'migration:%' then
    raise exception 'alias_invalid' using errcode = '22023';
  end if;
  update atum_private.alias_policy_versions set approved_at = coalesce(approved_at, now()),
      approved_by = coalesce(approved_by, p_operator)
    where version = p_version returning * into v;
  if not found then raise exception 'alias_invalid' using errcode = '22023'; end if;
  return jsonb_build_object('version', v.version, 'approvedAt', v.approved_at, 'approvedBy', v.approved_by,
    'roots', (select count(*) from atum_private.alias_reserved_roots where policy_version = v.version),
    'variants', (select coalesce(sum(cardinality(variants)), 0) from atum_private.alias_reserved_roots
      where policy_version = v.version));
end $$;

revoke all on function atum_private.alias_normalize(text), atum_private.alias_reserved_root(text, int),
  atum_private.alias_refusal(text, text, int, boolean), atum_private.alias_guard(),
  atum_private.alias_policy_version(), atum_private.alias_result(atum_private.aliases),
  atum_private.alias_replay(uuid, text, uuid, text, text, uuid), atum_private.alias_lock(text),
  atum_private.alias_valid_operator(text, text, uuid), atum_private.alias_target(uuid),
  atum_private.alias_request_lock(text, uuid),
  atum_private.alias_principal_live(atum.principals)
  from public, anon, authenticated, service_role;
revoke all on function atum.alias_check(text, text), atum.alias_lookup(text), atum.alias_of(uuid),
  atum.alias_claim(uuid, uuid, text, uuid), atum.alias_operator_reserve(text, text, text, uuid),
  atum.alias_operator_hold(text, text, uuid, text, uuid),
  atum.alias_operator_assign(text, text, uuid, bigint, text, boolean, uuid),
  atum.alias_operator_quarantine(text, text, bigint, text, uuid),
  atum.alias_operator_release(text, text, bigint, text, uuid), atum.alias_policy_approve(text, int)
  from public, anon, authenticated;
grant execute on function atum.alias_check(text, text), atum.alias_lookup(text), atum.alias_of(uuid),
  atum.alias_claim(uuid, uuid, text, uuid), atum.alias_operator_reserve(text, text, text, uuid),
  atum.alias_operator_hold(text, text, uuid, text, uuid),
  atum.alias_operator_assign(text, text, uuid, bigint, text, boolean, uuid),
  atum.alias_operator_quarantine(text, text, bigint, text, uuid),
  atum.alias_operator_release(text, text, bigint, text, uuid), atum.alias_policy_approve(text, int)
  to service_role;
