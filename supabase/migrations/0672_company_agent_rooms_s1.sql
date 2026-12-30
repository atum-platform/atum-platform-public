-- REQ-TEAMSPACE-SIMPLE-BASE-01 · S1-A · Migration 0672
-- Multi-Room Shared Bot Authority, Single App Review Hold Predicate,
-- Private CoS Wire Compatibility Adapter, GBrain Isolation Guard,
-- and Departure / Rejoin / Account-Deletion Erasure.
--
-- Standing Rule 1:
--   * Every new table lives in atum_private with RLS enabled and zero direct grants.
--   * Every new/wrapped function has SECURITY DEFINER, fixed search_path = pg_catalog, pg_temp,
--     schema-qualified names, and explicit REVOKE ALL from PUBLIC/anon/authenticated.
--   * Every renamed predecessor copy (`_pre_0672`) has EXECUTE revoked from all non-owner roles.
--   * None of 0655's 14 `company_s2_predecessors` functions are modified, preserving 0655's
--     installed_md5 and rollback contract intact.
--
-- Rollback: supabase/rollbacks/0672_company_agent_rooms_s1.down.sql
begin;
set local lock_timeout = '5s';

-- ── 0. Guards ────────────────────────────────────────────────────────────────────────────────
do $guard$
begin
  if to_regclass('atum_private.company_agent_rooms') is not null
    or to_regclass('atum_private.company_rollout_holds') is not null
    or to_regclass('atum_private.company_agent_rooms_predecessors') is not null then
    raise exception '0672 is already applied';
  end if;
  if to_regclass('atum_private.company_runtime_cutovers') is null
    or to_regclass('atum_private.company_turns') is null
    or to_regclass('atum_private.company_bot_profiles') is null
    or to_regclass('atum_private.company_brain_instances') is null
    or to_regclass('atum_private.account_deletion_scopes') is null
    or to_regprocedure('atum_private.account_deletion_cos_due_at(timestamptz,timestamptz,timestamptz)') is null
    or to_regprocedure('atum.company_turn(text,text,text,jsonb,text,jsonb)') is null
    or to_regprocedure('atum.company_turn_readers(text,text)') is null
    or to_regprocedure('atum.company_s2_health_report(text,jsonb)') is null
    or to_regprocedure('atum.company_private_cos_ensure(uuid,uuid,jsonb)') is null then
    raise exception '0672 requires 0395, 0573, 0586, 0648, 0655, 0659, and 0660';
  end if;
end $guard$;

-- ── 1. Predecessor Ledger (byte-for-byte rollback support) ───────────────────────────────────
create table atum_private.company_agent_rooms_predecessors (
  signature text primary key,
  mode text not null check (mode in ('wrap', 'replace', 'inject')),
  copy_signature text,
  ddl text not null,
  body_md5 text not null check (body_md5 ~ '^[0-9a-f]{32}$'),
  installed_md5 text check (installed_md5 ~ '^[0-9a-f]{32}$'),
  captured_at timestamptz not null default clock_timestamp(),
  check ((mode = 'wrap') = (copy_signature is not null))
);

create function pg_temp.s1_capture(p_signature text, p_mode text) returns text
language plpgsql as $$
declare
  v_oid oid := to_regprocedure(p_signature);
  v_ddl text; v_md5 text; v_name text := split_part(p_signature, '(', 1);
  v_head text; v_copy text; v_at integer;
begin
  if v_oid is null then raise exception '0672 predecessor missing: %', p_signature; end if;
  select md5(prosrc) into v_md5 from pg_proc where oid = v_oid;
  v_ddl := pg_get_functiondef(v_oid);
  if p_mode = 'wrap' then
    v_head := 'FUNCTION ' || v_name || '(';
    v_at := position(v_head in v_ddl);
    v_copy := v_name || '_pre_0672(' || substr(p_signature, length(v_name) + 2);
    if v_at = 0 or to_regprocedure(v_copy) is not null then
      raise exception '0672 predecessor copy refused: %', p_signature;
    end if;
    execute overlay(v_ddl placing 'FUNCTION ' || v_name || '_pre_0672(' from v_at for length(v_head));
    execute 'revoke all on function ' || v_copy || ' from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress';
    if (select md5(prosrc) from pg_proc where oid = to_regprocedure(v_copy)) is distinct from v_md5 then
      raise exception '0672 predecessor copy differs: %', p_signature;
    end if;
  end if;
  insert into atum_private.company_agent_rooms_predecessors(signature, mode, copy_signature, ddl, body_md5)
    values (p_signature, p_mode, v_copy, v_ddl, v_md5);
  return v_ddl;
end $$;

-- ── 2. Single App Review Hold Predicate ──────────────────────────────────────────────────────
-- Covers pinned companies, held principals as creator/current owner/actor, and held principals'
-- existing/future member flows (including joining an already-adopted company without rolling
-- the whole company back). Persists held company IDs through ownership transfer and detects
-- new held-principal company creations in-transaction before seed triggers.
create table atum_private.company_rollout_holds (
  id uuid primary key default gen_random_uuid(),
  subject_kind text not null check (subject_kind in ('company', 'principal')),
  subject_id uuid not null,
  hold_reason text not null check (length(btrim(hold_reason)) between 1 and 200),
  created_at timestamptz not null default clock_timestamp(),
  released_at timestamptz,
  released_by text,
  check ((released_at is null) = (released_by is null))
);
create unique index company_rollout_holds_active_subject
  on atum_private.company_rollout_holds(subject_kind, subject_id)
  where released_at is null;

-- Idempotent pinned App Review holds. Stored in atum_private.company_rollout_holds with no FK
-- to company_workspaces/principals so fresh local/CI DBs migrate cleanly AND zero mutations
-- touch Atum Review Team (c1c00001) or reviewer principal (c1c00002) rows.
insert into atum_private.company_rollout_holds(subject_kind, subject_id, hold_reason)
values
  ('company', 'c1c00001-0000-4000-8000-000000000001'::uuid, 'app_review_pinned_company:Atum Review Team'),
  ('principal', 'c1c00002-0000-4000-8000-000000000001'::uuid, 'app_review_pinned_reviewer:reviewer@example.invalid')
on conflict (subject_kind, subject_id) where released_at is null do nothing;

create function atum_private.company_rollout_principal_held(p_principal uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select p_principal is not null
    and exists (
      select 1 from atum_private.company_rollout_holds h
      where h.subject_kind = 'principal' and h.subject_id = p_principal and h.released_at is null
    )
$$;

create function atum_private.company_rollout_company_held(p_company uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select p_company is not null and (
    exists (
      select 1 from atum_private.company_rollout_holds h
      where h.subject_kind = 'company' and h.subject_id = p_company and h.released_at is null
    )
    or exists (
      select 1 from atum_private.company_workspaces w
      where w.principal = p_company
        and (
          atum_private.company_rollout_principal_held(w.created_by)
          or atum_private.company_rollout_principal_held(w.owner)
        )
    )
  )
$$;

-- One server predicate covering pinned company IDs, held principal as creator/owner/actor,
-- and held principal's member flows (even inside an already-adopted company).
create function atum_private.company_rollout_is_held(p_company uuid, p_actor uuid default null) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select atum_private.company_rollout_company_held(p_company)
    or atum_private.company_rollout_principal_held(p_actor)
$$;

-- Detect new reviewer company creations in-transaction BEFORE seed triggers (alphabetically first: a0_)
-- and persist held company IDs through company ownership transfer.
create function atum_private.company_rollout_hold_on_workspace() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if atum_private.company_rollout_principal_held(new.created_by)
    or atum_private.company_rollout_principal_held(new.owner)
    or (tg_op = 'UPDATE' and atum_private.company_rollout_principal_held(old.owner))
  then
    insert into atum_private.company_rollout_holds(subject_kind, subject_id, hold_reason)
    values (
      'company',
      new.principal,
      case
        when tg_op = 'INSERT' then 'inherited_from_held_creator_or_owner'
        else 'persisted_through_owner_transfer'
      end
    )
    on conflict (subject_kind, subject_id) where released_at is null do nothing;
  end if;
  return new;
end $$;

create trigger a0_company_rollout_hold_on_workspace
  before insert or update of owner on atum_private.company_workspaces
  for each row execute function atum_private.company_rollout_hold_on_workspace();

-- Prevent enabling S2 policy flags on a held company (switching off is always allowed).
create function atum_private.company_s2_policy_rollout_hold_guard() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if tg_op = 'UPDATE' and not (new.shared and not old.shared) and not (new.pairs and not old.pairs)
    and not (new.brain and not old.brain) and new.company = old.company then
    return new;
  end if;
  if (new.shared or new.pairs or new.brain) and atum_private.company_rollout_company_held(new.company) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;
  return new;
end $$;

create trigger a0_company_s2_policy_rollout_hold_guard
  before insert or update on atum_private.company_s2_policy
  for each row execute function atum_private.company_s2_policy_rollout_hold_guard();

-- ── 3. Multi-Room Authority Table & Manifest / Ensure / Erasure Tables ───────────────────────
create table atum_private.company_agent_rooms (
  id uuid primary key default gen_random_uuid(),
  company uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  executor uuid not null references atum.matrix_executors(id) on delete restrict,
  kind text not null check (kind in ('channel', 'dm')),
  channel uuid,
  member uuid,
  membership_incarnation uuid,
  admission_epoch bigint check (admission_epoch is null or admission_epoch between 1 and 9007199254740991),
  room_id text check (room_id is null or (length(room_id) between 4 and 512 and room_id ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$')),
  scope_epoch bigint not null default 1 check (scope_epoch between 1 and 9007199254740991),
  context_epoch bigint not null default 1 check (context_epoch between 1 and 9007199254740991),
  home_generation bigint not null default 1 check (home_generation between 1 and 9007199254740991),
  storage_id uuid not null unique default gen_random_uuid(),
  store_generation bigint not null default 1 check (store_generation between 1 and 9007199254740991),
  profile_digest text check (profile_digest is null or profile_digest ~ '^[a-f0-9]{64}$'),
  room_revision bigint not null default 1 check (room_revision between 1 and 9007199254740991),
  operation_id uuid,
  attempt_id uuid,
  creation_claimed_at timestamptz,
  manager_user text,
  locale text not null default 'en' check (locale in ('en', 'vi', 'ja', 'zh', 'zh-hant')),
  greeting_state text not null default 'pending' check (greeting_state in ('pending', 'publishing', 'published', 'retired')),
  status text not null default 'pending' check (status in ('pending', 'open', 'closing', 'closed', 'quarantined')),
  quarantine_reason text,
  retired_at timestamptz,
  purge_at timestamptz,
  purged_at timestamptz,
  purge_evidence jsonb,
  account_deletion_scheduled_request uuid references atum_private.account_deletion_requests(id),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  foreign key (company, channel) references atum_private.company_channels(company, id),
  foreign key (company, member) references atum_private.company_memberships(company, member),
  foreign key (company,member,membership_incarnation)
    references atum_private.company_private_cos_pairs(company,member,membership_incarnation),
  -- Disjoint shape CHECK: channel vs dm
  check (
    (kind = 'channel' and channel is not null and member is null and membership_incarnation is null and admission_epoch is null)
    or
    (kind = 'dm' and channel is null and member is not null and membership_incarnation is not null and admission_epoch is not null)
  ),
  check (status <> 'open' or room_id is not null),
  check (kind <> 'dm' or status not in ('pending','open') or (
    attempt_id is not null and operation_id is not null and profile_digest is not null
    and (room_id is null or (creation_claimed_at is not null and manager_user is not null))
  )),
  check (status <> 'quarantined' or quarantine_reason is not null),
  check (quarantine_reason is null or status in ('quarantined','closing','closed')),
  check (kind <> 'dm' or status not in ('closing', 'closed') or (retired_at is not null and purge_at is not null)),
  check (kind <> 'dm' or status not in ('pending', 'open') or (retired_at is null and purge_at is null and purged_at is null)),
  check (purge_at is null or retired_at is null or purge_at = retired_at + interval '30 days'),
  check (purged_at is null or (status = 'closed' and purge_evidence is not null)),
  check (purged_at is null or purged_at >= purge_at or account_deletion_scheduled_request is not null)
);

-- Globally unique bound Matrix room when non-null.
create unique index company_agent_rooms_room_id_uq
  on atum_private.company_agent_rooms(room_id) where room_id is not null;
-- One live default channel per (company, agent).
create unique index company_agent_rooms_one_channel
  on atum_private.company_agent_rooms(company, agent)
  where kind = 'channel' and status in ('pending', 'open');
-- At most one pending/open DM per (company, agent, member, admission_epoch) and per live member.
create unique index company_agent_rooms_one_dm_epoch
  on atum_private.company_agent_rooms(company, agent, member, admission_epoch)
  where kind = 'dm' and status in ('pending', 'open');
create unique index company_agent_rooms_one_live_dm
  on atum_private.company_agent_rooms(company, agent, member)
  where kind = 'dm' and status in ('pending', 'open');
-- Unique canonical membership_incarnation and attempt_id for non-quarantined rows.
create unique index company_agent_rooms_incarnation_uq
  on atum_private.company_agent_rooms(membership_incarnation)
  where membership_incarnation is not null and quarantine_reason is null;
create unique index company_agent_rooms_attempt_uq
  on atum_private.company_agent_rooms(attempt_id)
  where attempt_id is not null and quarantine_reason is null;
create index company_agent_rooms_agent_status
  on atum_private.company_agent_rooms(agent, status);
create index company_agent_rooms_member_dm
  on atum_private.company_agent_rooms(member, company) where kind = 'dm';

-- Monotonic manifest revision per serving agent.
create table atum_private.company_agent_room_manifests (
  agent uuid primary key references atum.principals(id) on delete restrict,
  company uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  -- Per-agent admission is an explicit operator action after the compatible runtime is proved.
  -- Seeding a channel alone must never redirect legacy clients or enable another writer.
  admitted_at timestamptz,
  manifest_revision bigint not null default 1 check (manifest_revision between 1 and 9007199254740991),
  updated_at timestamptz not null default clock_timestamp()
);

-- Deduplication ledger for explicit POST ensure on S1 multi-room companies.
create table atum_private.company_agent_room_ensure_requests (
  actor uuid not null references atum.principals(id),
  request uuid not null,
  company uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  room_key uuid not null references atum_private.company_agent_rooms(id) on delete restrict,
  membership_incarnation uuid not null,
  admission_epoch bigint not null check (admission_epoch between 1 and 9007199254740991),
  input jsonb not null,
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key (actor, request)
);

-- Deletion & verified erasure ledger for every DM room incarnation.
create table atum_private.company_agent_room_erasures (
  room_key uuid primary key references atum_private.company_agent_rooms(id) on delete restrict,
  company uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  member uuid not null references atum.principals(id) on delete restrict,
  membership_incarnation uuid not null,
  storage_id uuid not null,
  state text not null default 'scheduled' check (state in ('scheduled', 'claimed', 'verified_complete')),
  retired_at timestamptz not null,
  purge_at timestamptz not null,
  account_deletion_request uuid references atum_private.account_deletion_requests(id),
  claim_id uuid,
  claimed_by text check (claimed_by is null or length(btrim(claimed_by)) between 1 and 128),
  claimed_at timestamptz,
  lease_until timestamptz,
  verified_at timestamptz,
  receipt jsonb,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  check (purge_at = retired_at + interval '30 days'),
  check ((state = 'claimed') = (claim_id is not null and claimed_by is not null and claimed_at is not null and lease_until is not null)),
  check ((state = 'verified_complete') = (verified_at is not null and receipt is not null))
);
create index company_agent_room_erasures_due
  on atum_private.company_agent_room_erasures(state, purge_at) where state <> 'verified_complete';
create index company_agent_room_erasures_member
  on atum_private.company_agent_room_erasures(member, state);

do $rls$
declare t text;
begin
  foreach t in array array[
    'company_agent_rooms_predecessors',
    'company_rollout_holds',
    'company_agent_rooms',
    'company_agent_room_manifests',
    'company_agent_room_ensure_requests',
    'company_agent_room_erasures'
  ] loop
    execute format('alter table atum_private.%I enable row level security', t);
    execute format('revoke all on table atum_private.%I from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress', t);
  end loop;
end $rls$;

-- ── 4. Multi-Room Guard, Manifest Bump, Room Turn Close & Default Channel Seed ───────────────
create function atum_private.company_turns_close_room(p_agent uuid, p_room text, p_reason text) returns integer
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r record; n integer := 0;
  v_authority boolean := p_reason not in ('funding_unavailable', 'payer_stopped', 'model_refused');
begin
  if p_reason is null or p_agent is null or p_room is null then return 0; end if;
  for r in select t.id from atum_private.company_turns t
      where t.agent = p_agent and t.room = p_room
        and (t.state = 'open' or (v_authority and t.disposition in ('pending', 'reply', 'notice')))
      order by t.id for update loop
    perform atum_private.company_turn_begin_close(r.id, p_reason);
    if v_authority then
      update atum_private.company_turns
        set disposition = 'cancelled', window_expires_at = null,
            cancel_reason = p_reason, updated_at = clock_timestamp()
        where id = r.id and disposition in ('pending', 'reply', 'notice');
    end if;
    n := n + 1;
  end loop;
  return n;
end $$;

create function atum_private.company_agent_room_manifest_bump(p_company uuid, p_agent uuid) returns bigint
language sql security definer set search_path = pg_catalog, pg_temp as $$
  insert into atum_private.company_agent_room_manifests(agent, company, manifest_revision)
  values (p_agent, p_company, 1)
  on conflict (agent) do update
    set manifest_revision = atum_private.company_agent_room_manifests.manifest_revision + 1,
        updated_at = clock_timestamp()
  returning manifest_revision
$$;

create function atum_private.company_agent_rooms_guard() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  new.updated_at := clock_timestamp();
  -- Always allow closing/quarantining an existing room. Block creating/opening held scopes.
  if tg_op = 'INSERT' or new.status in ('pending', 'open') then
    if atum_private.company_rollout_company_held(new.company) then
      raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
    end if;
    if not exists (select from atum_private.company_ai_agents a where a.company=new.company
      and a.agent=new.agent and a.executor=new.executor) then raise exception 'matrix_denied'; end if;
    if new.kind = 'dm' and atum_private.company_rollout_is_held(new.company, new.member) then
      raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_actor_hold';
    end if;
  end if;
  return new;
end $$;

create trigger company_agent_rooms_guard
  before insert or update on atum_private.company_agent_rooms
  for each row execute function atum_private.company_agent_rooms_guard();

create function atum_private.company_agent_rooms_after_change() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum_private.company_agent_room_manifest_bump(new.company, new.agent);
  if tg_op = 'UPDATE' and old.room_id is not null and (
      (old.status = 'open' and new.status <> 'open')
      or new.context_epoch is distinct from old.context_epoch
      or new.room_revision is distinct from old.room_revision
      or new.room_id is distinct from old.room_id
    ) then
    perform atum_private.company_turns_close_room(
      new.agent,
      old.room_id,
      case
        when new.status = 'quarantined' then 'room_quarantined'
        when new.status in ('closing', 'closed') then 'room_closed'
        when new.context_epoch is distinct from old.context_epoch then 'context_epoch'
        else 'room_revision_changed'
      end
    );
  end if;
  return null;
end $$;

create trigger company_agent_rooms_after_change
  after insert or update of status, room_id, context_epoch, room_revision on atum_private.company_agent_rooms
  for each row execute function atum_private.company_agent_rooms_after_change();

-- Seed verified default channel for a serving shared company agent (excluding held companies).
create function atum_private.company_agent_room_seed_default(p_company uuid, p_agent uuid) returns uuid
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  c atum_private.company_runtime_cutovers;
  v_id uuid;
begin
  if atum_private.company_rollout_company_held(p_company) then
    return null;
  end if;
  select * into c from atum_private.company_runtime_cutovers
    where company = p_company and agent = p_agent and kind = 'company' and state = 'serving'
      and partition_channel is not null and partition_room is not null;
  if not found then return null; end if;
  if not exists (
    select 1 from atum_private.company_channels ch
    join atum_private.company_channel_rooms cr on cr.company = ch.company and cr.channel = ch.id
    where ch.company = c.company and ch.id = c.partition_channel
      and ch.state = 'active' and ch.visibility = 'public' and ch.system_key = 'default'
      and cr.room = c.partition_room
  ) then
    return null;
  end if;
  insert into atum_private.company_agent_rooms(
    company, agent, executor, kind, channel, room_id, status
  )
  values (
    c.company, c.agent, c.executor, 'channel', c.partition_channel, c.partition_room, 'open'
  )
  on conflict (company, agent) where kind = 'channel' and status in ('pending', 'open') do nothing
  returning id into v_id;
  if v_id is null then
    select id into v_id from atum_private.company_agent_rooms
      where company = c.company and agent = c.agent and kind = 'channel' and status in ('pending', 'open');
  end if;
  return v_id;
end $$;

-- Automatically seed the verified default channel row whenever a shared company cutover enters serving.
create function atum_private.company_agent_room_on_cutover_serving() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if new.kind = 'company' and new.state = 'serving' and (tg_op = 'INSERT' or old.state is distinct from 'serving') then
    perform atum_private.company_agent_room_seed_default(new.company, new.agent);
  end if;
  return null;
end $$;

create trigger company_agent_room_on_cutover_serving
  after insert or update of state on atum_private.company_runtime_cutovers
  for each row execute function atum_private.company_agent_room_on_cutover_serving();

-- Idempotent migration backfill for already-serving S2 shared company agents (excluding held companies).
do $seed_channels$
declare r record;
begin
  for r in
    select c.company, c.agent
    from atum_private.company_runtime_cutovers c
    where c.kind = 'company' and c.state = 'serving'
      and c.partition_channel is not null and c.partition_room is not null
      and not atum_private.company_rollout_company_held(c.company)
  loop
    perform atum_private.company_agent_room_seed_default(r.company, r.agent);
  end loop;
end $seed_channels$;

-- ── 5. Multi-Room Eligibility, Admission Incarnation & Private CoS Wire Adapter ──────────
create function atum_private.company_multi_room_eligible(p_company uuid, p_actor uuid default null) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select p_company is not null
    and not atum_private.company_rollout_is_held(p_company, p_actor)
    and exists (
      select 1
      from atum_private.company_runtime_cutovers c
      join atum_private.company_s2_policy sp on sp.company = c.company and sp.shared
      join atum_private.company_ai_agents a on a.company = c.company and a.agent = c.agent
      join atum_private.company_agent_room_manifests mf
        on mf.company = c.company and mf.agent = c.agent and mf.admitted_at is not null
      join atum_private.company_agent_rooms ch
        on ch.company = c.company and ch.agent = c.agent and ch.kind = 'channel' and ch.status = 'open'
        and ch.executor = c.executor and ch.channel = c.partition_channel and ch.room_id = c.partition_room
      where c.company = p_company and c.kind = 'company' and c.state = 'serving'
    )
$$;

-- 0395 already mints a fresh UUID at admission. Reuse that metadata so the
-- 0432 profile writer and 0648 profile reader agree with the frozen DM wire.
-- Never import the predecessor executor, home, room or conversation.
create function atum_private.company_agent_room_incarnation(
  p_company uuid, p_member uuid, p_admission_epoch bigint
) returns uuid
language plpgsql stable strict security definer set search_path = pg_catalog, pg_temp as $$
declare incarnation uuid;
begin
  select membership_incarnation into incarnation from atum_private.company_private_cos_pairs
    where company=p_company and member=p_member and membership_epoch=p_admission_epoch
      and state in ('uncreated','preparing','ready');
  if not found then raise exception 'matrix_denied'; end if;
  return incarnation;
end $$;

create function atum_private.company_agent_room_profile_digest(
  p_company uuid, p_agent uuid, p_incarnation uuid
) returns text
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select encode(sha256(convert_to(jsonb_build_object(
    'v', 1,
    'company', p_company,
    'agent', p_agent,
    'membershipIncarnation', p_incarnation,
    'profileRevision', coalesce(bp.profile_revision, 1),
    'definitionRevision', coalesce(bp.definition_revision, 1)
  )::text, 'UTF8')), 'hex')
  from (select 1) seed
  left join atum_private.company_bot_profiles bp on bp.company = p_company
$$;

-- Wrap 0395's company_private_cos_view (used by company_private_cos_read).
-- Strictly read-only on GET: zero mutations. Returns exact frozen uncreated, preparing (v1.1 or bound v1),
-- or ready shapes using the real shared bot identity and real scoped storage_id.
select pg_temp.s1_capture('atum_private.company_private_cos_view(uuid,uuid)', 'wrap');
create or replace function atum_private.company_private_cos_view(p_actor uuid, p_company uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  cm atum_private.company_memberships;
  c atum_private.company_runtime_cutovers;
  dm atum_private.company_agent_rooms;
  m atum.matrix_agents;
  v_incarnation uuid;
  v_pair jsonb;
begin
  if not atum_private.company_multi_room_eligible(p_company, p_actor) then
    if not atum_private.company_rollout_is_held(p_company,p_actor) and exists (
      select from atum_private.company_agent_room_manifests where company=p_company and admitted_at is not null
    ) then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
    return atum_private.company_private_cos_view_pre_0672(p_actor, p_company);
  end if;
  select cm_row.* into cm
  from atum_private.company_memberships cm_row
  join atum.principals h on h.id = cm_row.member
  join atum_private.company_workspaces w on w.principal = cm_row.company
  where cm_row.company = p_company and cm_row.member = p_actor and cm_row.state = 'active'
    and cm_row.admission_epoch > 0
    and h.kind = 'human' and h.state = 'active' and w.retired_at is null
  for share of cm_row, h, w;
  if not found then raise exception 'matrix_denied'; end if;

  select * into strict c from atum_private.company_runtime_cutovers
    where company = p_company and kind = 'company' and state = 'serving';
  select * into dm from atum_private.company_agent_rooms
    where company = p_company and agent = c.agent and kind = 'dm'
      and member = p_actor and admission_epoch = cm.admission_epoch
      and status in ('pending', 'open');

  if not found then
    v_incarnation := atum_private.company_agent_room_incarnation(p_company, p_actor, cm.admission_epoch);
    v_pair := jsonb_build_object(
      'companyPrincipal', p_company,
      'memberPrincipal', p_actor,
      'membershipIncarnation', v_incarnation
    );
    return jsonb_build_object(
      'schemaVersion', 1,
      'state', 'uncreated',
      'pair', v_pair,
      'greetingState', 'pending'
    );
  end if;

  v_pair := jsonb_build_object(
    'companyPrincipal', dm.company,
    'memberPrincipal', dm.member,
    'membershipIncarnation', dm.membership_incarnation
  );

  -- Pending attempt whose Matrix room has not been bound yet: exact v1.1 preparing view with operationId.
  if dm.status = 'pending' and dm.room_id is null then
    return jsonb_build_object(
      'schemaVersion', 2,
      'profile', 'atum.company-private-cos/1.1',
      'state', 'preparing',
      'pair', v_pair,
      'greetingState', 'pending',
      'operationId', dm.operation_id
    );
  end if;

  select * into m from atum.matrix_agents where owner = dm.company and principal = dm.agent;
  if not found then raise exception 'matrix_unavailable' using errcode = 'PT503'; end if;

  -- Bound preparing (room bound for join) or ready view: real storage_id, real shared bot identity, zero placeholder.
  return jsonb_build_object(
    'schemaVersion', 1,
    'state', case when dm.status = 'open' then 'ready' else 'preparing' end,
    'pair', v_pair,
    'greetingState', case
      when dm.status = 'open' then
        case when dm.greeting_state = 'published' then 'published' else 'pending' end
      else
        case when dm.greeting_state = 'publishing' then 'publishing' else 'pending' end
    end,
    'binding', jsonb_build_object(
      'scope', jsonb_build_object(
        'pair', v_pair,
        'authorityEpoch', dm.scope_epoch,
        'contextEpoch', dm.context_epoch,
        'homeGeneration', dm.home_generation
      ),
      'agentPrincipal', dm.agent,
      'agentUserId', m.matrix_user,
      'executorId', dm.executor,
      'homeId', dm.storage_id,
      'roomId', dm.room_id,
      'storeGeneration', dm.store_generation,
      'profileDigest', coalesce(dm.profile_digest, atum_private.company_agent_room_profile_digest(dm.company, dm.agent, dm.membership_incarnation))
    )
  );
end $$;

-- Wrap 0395's company_private_cos_ensure.
-- Serializes on membership, deduplicates by (actor, request_id, input, incarnation), rejects
-- conflicting/stale replays, and ALWAYS returns schemaVersion 2 `atum.company-private-cos/1.1`
-- preparing receipt with operationId (never a ready triple through POST).
select pg_temp.s1_capture('atum.company_private_cos_ensure(uuid,uuid,jsonb)', 'wrap');
create or replace function atum.company_private_cos_ensure(p_actor uuid, p_company uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  cm atum_private.company_memberships;
  c atum_private.company_runtime_cutovers;
  dm atum_private.company_agent_rooms;
  prior atum_private.company_agent_room_ensure_requests;
  request_id uuid;
  v_incarnation uuid;
  v_digest text;
  v_pair jsonb;
  v_result jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(
      p_input, array['schemaVersion', 'requestId', 'action', 'trigger'], array['locale'])
    or p_input->'schemaVersion' is distinct from '1'::jsonb or atum_private.json_uuid(p_input->'requestId') is not true
    or p_input->>'action' is distinct from 'ensure' or coalesce(p_input->>'trigger','') not in ('dm_open', 'first_company_visit')
    or (p_input ? 'locale' and coalesce(p_input->>'locale','') not in ('en', 'vi', 'ja', 'zh', 'zh-hant'))
  then
    raise exception 'matrix_invalid';
  end if;

  -- Serialize on membership BEFORE checking eligibility/replay.
  perform pg_advisory_xact_lock(hashtextextended('company-private-cos:' || p_company::text || ':' || p_actor::text, 377));

  request_id := (p_input->>'requestId')::uuid;
  -- Pin the route under the same workspace/manifest locks as ownership and adoption changes.
  perform 1 from atum_private.company_workspaces where principal = p_company for share;
  perform 1 from atum_private.company_agent_room_manifests where company = p_company for update;
  if not atum_private.company_multi_room_eligible(p_company, p_actor) then
    if exists (select from atum_private.company_agent_room_ensure_requests where actor=p_actor and request=request_id)
      or (not atum_private.company_rollout_is_held(p_company,p_actor) and exists (
        select from atum_private.company_agent_room_manifests where company=p_company and admitted_at is not null))
    then raise exception 'matrix_request_conflict' using errcode = 'PT409'; end if;
    return atum.company_private_cos_ensure_pre_0672(p_actor, p_company, p_input);
  end if;

  select cm_row.* into cm
  from atum_private.company_memberships cm_row
  join atum.principals h on h.id = cm_row.member
  join atum_private.company_workspaces w on w.principal = cm_row.company
  where cm_row.company = p_company and cm_row.member = p_actor and cm_row.state = 'active'
    and cm_row.admission_epoch > 0
    and h.kind = 'human' and h.state = 'active' and w.retired_at is null
  for share of cm_row, h, w;
  if not found then raise exception 'matrix_denied'; end if;

  perform 1 from atum_private.company_s2_policy where company=p_company and shared for share;
  if not found or not atum_private.company_multi_room_eligible(p_company,p_actor) then
    raise exception 'matrix_denied';
  end if;
  select * into c from atum_private.company_runtime_cutovers
    where company = p_company and kind = 'company' and state = 'serving' for share;
  if not found then raise exception 'matrix_unavailable' using errcode = 'PT503'; end if;

  if exists (select from atum_private.company_private_cos_ensure_requests where actor=p_actor and request=request_id) then
    raise exception 'matrix_request_conflict' using errcode = 'PT409';
  end if;
  v_incarnation := atum_private.company_agent_room_incarnation(p_company, p_actor, cm.admission_epoch);

  select * into prior from atum_private.company_agent_room_ensure_requests
    where actor = p_actor and request = request_id;
  if found then
    if prior.company <> p_company
      or prior.membership_incarnation <> v_incarnation
      or prior.admission_epoch <> cm.admission_epoch
      or prior.input <> p_input
      or not exists (select from atum_private.company_agent_rooms where id=prior.room_key and status in ('pending','open'))
    then
      raise exception 'matrix_request_conflict' using errcode = 'PT409';
    end if;
    return prior.result;
  end if;
  select * into dm from atum_private.company_agent_rooms
    where company = p_company and agent = c.agent and kind = 'dm'
      and member = p_actor and admission_epoch = cm.admission_epoch
      and status in ('pending', 'open')
    for update;

  if not found then
    v_digest := atum_private.company_agent_room_profile_digest(p_company, c.agent, v_incarnation);
    insert into atum_private.company_agent_rooms(
      company, agent, executor, kind, member, membership_incarnation, admission_epoch,
      profile_digest, operation_id, attempt_id, locale, status
    )
    values (
      p_company, c.agent, c.executor, 'dm', p_actor, v_incarnation, cm.admission_epoch,
      v_digest, request_id, gen_random_uuid(), coalesce(p_input->>'locale', 'en'), 'pending'
    )
    returning * into dm;
  elsif p_input ? 'locale' and dm.status = 'pending' and dm.locale <> p_input->>'locale' then
    update atum_private.company_agent_rooms
      set locale = p_input->>'locale', updated_at = clock_timestamp()
      where id = dm.id
      returning * into dm;
  end if;

  v_pair := jsonb_build_object(
    'companyPrincipal', dm.company,
    'memberPrincipal', dm.member,
    'membershipIncarnation', dm.membership_incarnation
  );
  v_result := jsonb_build_object(
    'schemaVersion', 2,
    'profile', 'atum.company-private-cos/1.1',
    'state', 'preparing',
    'pair', v_pair,
    'greetingState', 'pending',
    'operationId', request_id
  );
  insert into atum_private.company_agent_room_ensure_requests(
    actor, request, company, agent, room_key, membership_incarnation, admission_epoch, input, result
  ) values (
    p_actor, request_id, p_company, c.agent, dm.id, dm.membership_incarnation, cm.admission_epoch, p_input, v_result
  );
  return v_result;
end $$;

-- Extend company_private_cos_spend to include S1 multi-room member DM turns in aggregate admin totals
-- (member-level numeric spend only — zero DM content!).
select pg_temp.s1_capture('atum.company_private_cos_spend(uuid,uuid,date)', 'replace');
create or replace function atum.company_private_cos_spend(p_actor uuid, p_company uuid, p_local_date date) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare totals jsonb;
begin
  if atum_private.company_role_v13(p_actor, p_company) not in ('owner', 'admin') then raise exception 'matrix_denied'; end if;
  if p_local_date is null or p_local_date < current_date - interval '366 days' or p_local_date > current_date then
    raise exception 'matrix_invalid';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
      'memberPrincipal', x.member_id,
      'category', 'private_cos',
      'reservedMicroProtons', x.reserved,
      'settledMicroProtons', x.settled,
      'runCount', x.runs
    ) order by x.member_id), '[]'::jsonb)
  into totals
  from (
    select u.member_id,
      coalesce(sum(u.reserved), 0)::bigint as reserved,
      coalesce(sum(u.settled), 0)::bigint as settled,
      sum(u.runs)::bigint as runs
    from (
      select r.requester as member_id, coalesce(f.ceiling, 0)::bigint as reserved,
        coalesce(f.charged, 0)::bigint as settled, 1::bigint as runs
      from atum_private.company_ai_runs r
      left join atum_private.company_funding_reservations f on f.task = r.task
      where r.company = p_company and r.scope_kind = 'company_private_cos'
        and r.created_at >= p_local_date::timestamptz and r.created_at < (p_local_date + 1)::timestamptz
      union all
      select t.member as member_id, coalesce(t.ceiling, 0)::bigint as reserved,
        coalesce(t.charged, 0)::bigint as settled, 1::bigint as runs
      from atum_private.company_turns t
      where t.company = p_company and t.audience = 'member' and t.admitted
        and t.opened_at >= p_local_date::timestamptz and t.opened_at < (p_local_date + 1)::timestamptz
    ) u
    group by u.member_id
  ) x;
  return jsonb_build_object(
    'schemaVersion', 1,
    'companyPrincipal', p_company,
    'localDate', p_local_date,
    'totals', totals
  );
end $$;

-- ── 6. Room Bootstrap Lifecycle RPCs (claim / bind / recover / open / bot_left / quarantine) ─
create function atum.company_agent_room_claim_pending(p_company uuid, p_member uuid, p_operation_id uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  dm atum_private.company_agent_rooms;
  cm atum_private.company_memberships;
  w atum_private.company_workspaces;
  ma atum.matrix_agents;
  mg atum_private.company_channel_manager;
  v_member_user text;
  v_mapping_count bigint;
  v_first boolean;
begin
  if p_company is null or p_member is null or p_operation_id is null then
    raise exception 'matrix_invalid';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('company-private-cos:' || p_company::text || ':' || p_member::text, 377));
  perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null for share;
  perform 1 from atum_private.company_s2_policy where company=p_company and shared for share;
  if not atum_private.company_multi_room_eligible(p_company, p_member) then
    raise exception 'matrix_denied';
  end if;
  select * into dm from atum_private.company_agent_rooms
    where company = p_company and member = p_member and kind = 'dm'
      and status = 'pending' and id in (
        select room_key from atum_private.company_agent_room_ensure_requests
        where actor=p_member and company=p_company and request=p_operation_id
      )
    for update;
  if not found then raise exception 'matrix_denied'; end if;

  select * into cm from atum_private.company_memberships
    where company = dm.company and member = dm.member and state = 'active'
      and admission_epoch = dm.admission_epoch for share;
  if not found or not atum_private.company_s2_audience_live(dm.agent)
    or not exists (select from atum_private.company_ai_agents a where a.company=dm.company
      and a.agent=dm.agent and a.executor=dm.executor and a.enabled and a.state <> 'attention' for share)
    or not exists (
    select 1 from atum.principals h where h.id = dm.member and h.kind = 'human' and h.state = 'active' for share
  ) then
    raise exception 'matrix_denied';
  end if;

  select * into w from atum_private.company_workspaces where principal = dm.company and retired_at is null for share;
  select * into ma from atum.matrix_agents where owner = dm.company and principal = dm.agent for share;
  select * into mg from atum_private.company_channel_manager
    where singleton and assignment_state = 'active' and session_state = 'active' and trust = 'active'
    for share;
  if w.principal is null or ma.principal is null or mg.executor is null then
    raise exception 'matrix_denied';
  end if;

  select min(hu.matrix_user), count(*) into v_member_user, v_mapping_count
  from atum.principal_identities i
  join atum_private.human_matrix_users hu
    on hu.principal = i.principal and hu.issuer = i.issuer and hu.mas_user = i.subject
  where i.principal = dm.member and i.issuer = w.issuer;
  if v_mapping_count <> 1 or v_member_user is null or v_member_user = ma.matrix_user or mg.matrix_user in (v_member_user,ma.matrix_user) then
    raise exception 'matrix_denied';
  end if;

  v_first := dm.creation_claimed_at is null;
  if v_first then
    update atum_private.company_agent_rooms
      set creation_claimed_at=clock_timestamp(), manager_user=mg.matrix_user where id=dm.id;
  elsif dm.manager_user is distinct from mg.matrix_user then
    raise exception 'matrix_denied';
  end if;
  return jsonb_build_object(
    'schemaVersion', 1,
    'roomKey', dm.id,
    'attemptId', dm.attempt_id,
    'companyId', dm.company,
    'agentPrincipal', dm.agent,
    'executorId', dm.executor,
    'memberPrincipal', dm.member,
    'membershipIncarnation', dm.membership_incarnation,
    'admissionEpoch', dm.admission_epoch,
    'storageId', dm.storage_id,
    'roomId', dm.room_id,
    'state', case when dm.room_id is not null then 'bound' when v_first then 'create' else 'recover' end,
    'classification', 'company_private_cos',
    'roomType', 'io.atum.assistant',
    'roomName', atum_private.company_cos_name(dm.company),
    'roomVersion', '11',
    'preset', 'private_chat',
    'direct', true,
    'encrypted', false,
    'historyVisibility', 'joined',
    'joinRule', 'invite',
    'guestAccess', 'forbidden',
    'managerPower', 100,
    'participantPower', 0,
    'invitePower', 100,
    'managerLeaves', true,
    'powerLevels', jsonb_build_object(
      'users', jsonb_build_object(mg.matrix_user, 100, v_member_user, 0, ma.matrix_user, 0),
      'users_default', 0, 'events_default', 0, 'state_default', 100,
      'invite', 100, 'kick', 100, 'ban', 100, 'redact', 100,
      'events', jsonb_build_object(
        'm.room.join_rules', 100, 'm.room.power_levels', 100,
        'm.room.history_visibility', 100, 'm.room.encryption', 100,
        'm.room.guest_access', 100, 'm.room.name', 100, 'm.room.avatar', 100,
        'm.room.topic', 100, 'io.atum.company_private_cos', 100,
        'm.room.server_acl', 100, 'm.room.tombstone', 100
      )
    ),
    'participants', jsonb_build_array(
      jsonb_build_object('role', 'member', 'userId', v_member_user),
      jsonb_build_object('role', 'agent', 'userId', ma.matrix_user)
    ),
    'marker', jsonb_build_object(
      'type', 'io.atum.company_private_cos',
      'stateKey', '',
      'content', jsonb_build_object(
        'v', 1,
        'classification', 'company_private_cos',
        'companyId', dm.company,
        'membershipIncarnation', dm.membership_incarnation,
        'executorId', dm.executor,
        'attemptId', dm.attempt_id
      )
    ),
    'manager', jsonb_build_object(
      'executorId', mg.executor,
      'userId', mg.matrix_user,
      'assignmentEpoch', mg.assignment_epoch
    )
  );
end $$;

-- Bind a newly created Matrix room to a pending DM attempt so GET can return a bound preparing
-- view for human join and the room manifest authorizes join-only for the shared bot.
create function atum.company_agent_room_bind_pending(
  p_room_key uuid, p_attempt_id uuid, p_room_id text, p_proof jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  dm atum_private.company_agent_rooms;
  v_plan jsonb;
begin
  if p_room_key is null or p_attempt_id is null
    or coalesce(p_room_id, '') !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or p_proof is null or jsonb_typeof(p_proof) <> 'object'
    or not coalesce(atum_private.json_keys_exact(p_proof, array[
      'creatorUserId', 'roomVersion', 'roomType', 'encrypted', 'tombstoned',
      'marker', 'powerLevels'
    ]), false)
    or p_proof->'roomVersion' is distinct from '"11"'::jsonb
    or p_proof->'roomType' is distinct from '"io.atum.assistant"'::jsonb
    or p_proof->'encrypted' <> 'false'::jsonb
    or p_proof->'tombstoned' <> 'false'::jsonb
  then
    raise exception 'matrix_invalid';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('company-private-cos:' || company::text || ':' || member::text, 377))
    from atum_private.company_agent_rooms where id=p_room_key and kind='dm';
  select * into dm from atum_private.company_agent_rooms
    where id = p_room_key and kind = 'dm' and attempt_id = p_attempt_id for update;
  if not found or dm.status <> 'pending' then raise exception 'matrix_denied'; end if;

  if not atum_private.company_multi_room_eligible(dm.company, dm.member) or not atum_private.company_s2_audience_live(dm.agent) then
    raise exception 'matrix_denied';
  end if;
  if not exists (
    select 1 from atum_private.company_memberships cm
    join atum.principals h on h.id = cm.member and h.kind = 'human' and h.state = 'active'
    where cm.company = dm.company and cm.member = dm.member and cm.state = 'active'
      and cm.admission_epoch = dm.admission_epoch
  ) then
    raise exception 'matrix_denied';
  end if;
  if dm.creation_claimed_at is null then raise exception 'matrix_denied'; end if;
  v_plan := atum.company_agent_room_claim_pending(dm.company, dm.member, dm.operation_id);
  if v_plan->>'roomKey' is distinct from dm.id::text
    or p_proof->>'creatorUserId' is distinct from dm.manager_user
    or p_proof->'marker' is distinct from v_plan->'marker'
    or p_proof->'powerLevels' is distinct from v_plan->'powerLevels'
  then raise exception 'matrix_denied'; end if;

  if dm.room_id is not null then
    if dm.room_id <> p_room_id then
      raise exception 'matrix_request_conflict' using errcode = 'PT409';
    end if;
  else
    update atum_private.company_agent_rooms
      set room_id = p_room_id, room_revision = room_revision + 1, updated_at = clock_timestamp()
      where id = dm.id
      returning * into dm;
  end if;

  return jsonb_build_object(
    'schemaVersion', 1,
    'roomKey', dm.id,
    'roomId', dm.room_id,
    'status', dm.status,
    'roomRevision', dm.room_revision
  );
end $$;

-- Recover uncertain Matrix room creation by exact creator/attempt marker, binding the canonical
-- room and quarantining any duplicate Matrix rooms created for the same attempt.
create function atum.company_agent_room_recover(
  p_room_key uuid, p_attempt_id uuid, p_canonical_room_id text,
  p_duplicate_room_ids text[], p_proof jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  dm atum_private.company_agent_rooms;
  v_dup text;
  v_quarantined integer := 0;
begin
  perform atum.company_agent_room_bind_pending(p_room_key, p_attempt_id, p_canonical_room_id, p_proof);
  select * into strict dm from atum_private.company_agent_rooms where id = p_room_key for update;

  if p_duplicate_room_ids is not null then
    foreach v_dup in array p_duplicate_room_ids loop
      if coalesce(v_dup, '') !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$' or v_dup = p_canonical_room_id then
        raise exception 'matrix_invalid';
      end if;
      insert into atum_private.company_agent_rooms(
        company, agent, executor, kind, member, membership_incarnation, admission_epoch,
        room_id, profile_digest, attempt_id, locale, status, quarantine_reason
      ) values (
        dm.company, dm.agent, dm.executor, 'dm', dm.member, dm.membership_incarnation, dm.admission_epoch,
        v_dup, dm.profile_digest, dm.attempt_id, dm.locale, 'quarantined', 'duplicate_attempt_room'
      )
      on conflict (room_id) where room_id is not null do nothing;
      if found then v_quarantined := v_quarantined + 1; end if;
    end loop;
  end if;

  return jsonb_build_object(
    'schemaVersion', 1,
    'roomKey', dm.id,
    'canonicalRoomId', dm.room_id,
    'quarantinedCount', v_quarantined,
    'status', dm.status
  );
end $$;

-- Open a pending DM room ONLY after verifying both human and shared bot joined, zero pending
-- invites, manager gone, exact io.atum.company_private_cos v1 marker, protected power levels
-- (manager 100, participants 0), room v11, unencrypted, no tombstone, and live membership/epoch.
create function atum.company_agent_room_complete_open(
  p_room_key uuid, p_attempt_id uuid, p_room_id text, p_proof jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  dm atum_private.company_agent_rooms;
  v_pending_invites bigint;
  v_joined_count bigint;
  v_plan jsonb;
begin
  if p_room_key is null or p_attempt_id is null
    or coalesce(p_room_id, '') !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or p_proof is null or jsonb_typeof(p_proof) <> 'object'
    or not coalesce(atum_private.json_keys_exact(p_proof, array[
      'botJoined', 'memberJoined', 'pendingInvitesCount', 'joinedCount', 'managerLeft', 'joinedUserIds',
      'roomVersion', 'roomType', 'joinRule', 'historyVisibility', 'guestAccess',
      'marker', 'powerLevels', 'encrypted', 'tombstoned'
    ]), false)
  then
    raise exception 'matrix_invalid';
  end if;

  v_pending_invites := atum_private.json_int(p_proof->'pendingInvitesCount', 0, 100000);
  v_joined_count := atum_private.json_int(p_proof->'joinedCount', 0, 100000);
  if p_proof->'botJoined' <> 'true'::jsonb
    or p_proof->'memberJoined' <> 'true'::jsonb
    or v_pending_invites is distinct from 0
    or v_joined_count is distinct from 2
    or p_proof->'managerLeft' <> 'true'::jsonb
    or p_proof->'roomVersion' is distinct from '"11"'::jsonb
    or p_proof->'roomType' is distinct from '"io.atum.assistant"'::jsonb
    or p_proof->'joinRule' is distinct from '"invite"'::jsonb
    or p_proof->'historyVisibility' is distinct from '"joined"'::jsonb
    or p_proof->'guestAccess' is distinct from '"forbidden"'::jsonb
    or p_proof->'encrypted' <> 'false'::jsonb
    or p_proof->'tombstoned' <> 'false'::jsonb
  then
    raise exception 'matrix_denied';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('company-private-cos:' || company::text || ':' || member::text, 377))
    from atum_private.company_agent_rooms where id=p_room_key and kind='dm';
  select * into dm from atum_private.company_agent_rooms
    where id = p_room_key and kind = 'dm' and attempt_id = p_attempt_id for update;
  if not found then raise exception 'matrix_denied'; end if;

  if not atum_private.company_multi_room_eligible(dm.company, dm.member) or not atum_private.company_s2_audience_live(dm.agent) then
    raise exception 'matrix_denied';
  end if;
  -- A delayed completion CANNOT revive a departed or epoch-rotated membership.
  if not exists (
    select 1 from atum_private.company_memberships cm
    join atum.principals h on h.id = cm.member and h.kind = 'human' and h.state = 'active'
    join atum_private.company_workspaces w on w.principal = cm.company and w.retired_at is null
    where cm.company = dm.company and cm.member = dm.member and cm.state = 'active'
      and cm.admission_epoch = dm.admission_epoch
  ) then
    raise exception 'matrix_denied';
  end if;

  if dm.status = 'open' then
    if dm.room_id <> p_room_id then raise exception 'matrix_request_conflict' using errcode = 'PT409'; end if;
    return jsonb_build_object(
      'schemaVersion', 1, 'roomKey', dm.id, 'roomId', dm.room_id,
      'status', dm.status, 'roomRevision', dm.room_revision
    );
  end if;

  if dm.status <> 'pending' or dm.room_id is null or dm.creation_claimed_at is null then
    raise exception 'matrix_denied';
  end if;
  if dm.room_id <> p_room_id then
    raise exception 'matrix_request_conflict' using errcode = 'PT409';
  end if;

  v_plan := atum.company_agent_room_claim_pending(dm.company, dm.member, dm.operation_id);
  if v_plan->>'roomKey' is distinct from dm.id::text
    or p_proof->'marker' is distinct from v_plan->'marker'
    or p_proof->'powerLevels' is distinct from v_plan->'powerLevels'
    or jsonb_typeof(p_proof->'joinedUserIds') is distinct from 'array'
    or jsonb_array_length(p_proof->'joinedUserIds') <> 2
    or not (p_proof->'joinedUserIds' @> jsonb_build_array(
      v_plan#>'{participants,0,userId}', v_plan#>'{participants,1,userId}'))
  then raise exception 'matrix_denied'; end if;
  update atum_private.company_agent_rooms
    set room_id = p_room_id,
        status = 'open',
        room_revision = room_revision + 1,
        updated_at = clock_timestamp()
    where id = dm.id
    returning * into dm;

  return jsonb_build_object(
    'schemaVersion', 1,
    'roomKey', dm.id,
    'roomId', dm.room_id,
    'status', dm.status,
    'roomRevision', dm.room_revision
  );
end $$;

create function atum.company_agent_room_quarantine(p_room_key uuid, p_reason text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare dm atum_private.company_agent_rooms;
begin
  if p_room_key is null or coalesce(length(btrim(p_reason)), 0) not between 1 and 200 then
    raise exception 'matrix_invalid';
  end if;
  select * into dm from atum_private.company_agent_rooms where id = p_room_key for update;
  if not found or dm.kind <> 'dm' or dm.status not in ('pending','open','quarantined') then
    raise exception 'matrix_denied';
  end if;
  update atum_private.company_agent_rooms
    set status = 'quarantined',
        quarantine_reason = btrim(p_reason),
        room_revision = room_revision + 1,
        updated_at = clock_timestamp()
    where id = dm.id
    returning * into dm;
  return jsonb_build_object(
    'schemaVersion', 1, 'roomKey', dm.id, 'status', dm.status, 'quarantineReason', dm.quarantine_reason
  );
end $$;

create function atum.company_agent_room_bot_left(p_room_key uuid, p_evidence jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare dm atum_private.company_agent_rooms; v_at timestamptz;
begin
  if p_room_key is null or p_evidence is null or jsonb_typeof(p_evidence) <> 'object'
    or not coalesce(atum_private.json_keys_exact(p_evidence, array['botLeft', 'observedAt']), false)
    or p_evidence->'botLeft' <> 'true'::jsonb
    or jsonb_typeof(p_evidence->'observedAt') <> 'string'
  then
    raise exception 'matrix_invalid';
  end if;
  begin
    v_at := (p_evidence->>'observedAt')::timestamptz;
  exception when others then raise exception 'matrix_invalid';
  end;
  select * into dm from atum_private.company_agent_rooms where id = p_room_key and kind = 'dm' for update;
  if not found or dm.status not in ('closing', 'closed') then raise exception 'matrix_denied'; end if;
  if not isfinite(v_at) or v_at < dm.retired_at or v_at > clock_timestamp() then raise exception 'matrix_invalid'; end if;
  if dm.status = 'closing' then
    update atum_private.company_agent_rooms
      set status = 'closed', room_revision = room_revision + 1, updated_at = clock_timestamp()
      where id = dm.id
      returning * into dm;
  end if;
  return jsonb_build_object(
    'schemaVersion', 1, 'roomKey', dm.id, 'status', dm.status, 'observedAt', v_at
  );
end $$;

-- ── 7. Versioned Monotonic-Revision Room Manifest Projection ─────────────────────────────────
create function atum_private.company_agent_room_manifest_json(
  p_company uuid, p_agent uuid, p_generation bigint
) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  c atum_private.company_runtime_cutovers;
  ma atum.matrix_agents;
  v_rev bigint;
  v_rooms jsonb;
begin
  if not atum_private.company_multi_room_eligible(p_company, null) then
    raise exception 'matrix_denied';
  end if;
  select * into c from atum_private.company_runtime_cutovers
    where company = p_company and agent = p_agent and kind = 'company' and state = 'serving';
  if not found or not atum_private.company_s2_audience_live(p_agent) then
    raise exception 'matrix_denied';
  end if;
  select * into ma from atum.matrix_agents where owner = p_company and principal = p_agent;
  if not found then raise exception 'matrix_denied'; end if;

  select coalesce(m.manifest_revision, 1) into v_rev
  from (select 1) seed
  left join atum_private.company_agent_room_manifests m on m.agent = p_agent;

  select coalesce(jsonb_agg(jsonb_build_object(
    'roomKey', r.id,
    'roomId', r.room_id,
    'kind', r.kind,
    'phase', r.status,
    'joinOnly', (r.status = 'pending'),
    'channelId', r.channel,
    'memberPrincipal', r.member,
    'membershipIncarnation', r.membership_incarnation,
    'admissionEpoch', r.admission_epoch,
    'scopeEpoch', r.scope_epoch,
    'contextEpoch', r.context_epoch,
    'storageId', r.storage_id,
    'storeGeneration', r.store_generation,
    'roomRevision', r.room_revision
  ) order by case r.kind when 'channel' then 0 else 1 end, r.created_at, r.id), '[]'::jsonb)
  into v_rooms
  from atum_private.company_agent_rooms r
  where r.company = p_company and r.agent = p_agent and r.executor = c.executor
    and r.room_id is not null
    and (
      (r.kind = 'channel' and r.status = 'open')
      or (
        r.kind = 'dm' and r.status in ('open', 'pending')
        and not atum_private.company_rollout_is_held(r.company, r.member)
        and exists (
          select 1 from atum_private.company_memberships cm
          join atum.principals h on h.id = cm.member and h.kind = 'human' and h.state = 'active'
          where cm.company = r.company and cm.member = r.member and cm.state = 'active'
            and cm.admission_epoch = r.admission_epoch
        )
      )
    );

  return jsonb_build_object(
    'schemaVersion', 1,
    'companyId', p_company,
    'agentPrincipal', p_agent,
    'agentUserId', ma.matrix_user,
    'generation', p_generation,
    'contextEpoch', c.context_epoch,
    'manifestRevision', v_rev,
    'defaultChannelRoom', c.partition_room,
    'rooms', v_rooms
  );
end $$;

create function atum.company_agent_room_manifest(p_credential text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare b jsonb;
begin
  b := atum.company_host_binding(p_credential);
  if b#>>'{audience,kind}' is distinct from 'company' then
    raise exception 'matrix_denied';
  end if;
  return atum_private.company_agent_room_manifest_json(
    (b->>'companyId')::uuid, (b->>'agent')::uuid, (b->>'generation')::bigint
  );
end $$;

create function atum.host_company_room_manifest(
  p_computer uuid, p_incarnation uuid, p_digest text,
  p_owner uuid, p_agent uuid, p_generation bigint
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare r jsonb; b jsonb;
begin
  r := atum_private.host_bridge_binding(p_computer, p_incarnation, p_digest, p_owner, p_agent);
  if (r->>'generation')::bigint is distinct from p_generation then
    raise exception 'runtime_binding_invalid';
  end if;
  b := atum_private.company_host_agent_binding(p_agent);
  if (b->>'owner', b->>'computer', b->>'incarnation', (b->>'generation')::bigint)
      is distinct from (p_owner::text, p_computer::text, p_incarnation::text, p_generation)
    or b#>>'{audience,kind}' is distinct from 'company'
  then
    raise exception 'runtime_binding_invalid';
  end if;
  return atum_private.company_agent_room_manifest_json(p_owner, p_agent, p_generation);
end $$;

-- ── 8. Multi-Room S2 Admission, Open-Turn Index, Turn Authority, Readers & Health ────────────
-- Change open-turn unique index from (agent) to (agent, room): one open turn per room on a shared
-- agent without false busy across rooms, while preserving strict per-room serialization.
drop index atum_private.company_turns_one_open;
create unique index company_turns_one_open
  on atum_private.company_turns(agent, room) where state = 'open';

-- Helper: allowed joined/invited room sets for an S2 serving agent.
create function atum_private.company_s2_allowed_rooms(
  p_agent uuid, p_partition_room text, p_include_pending boolean default true
) returns text[]
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(array_agg(distinct room_id order by room_id), '{}'::text[])
  from (
    select p_partition_room as room_id where p_partition_room is not null
    union all
    select r.room_id
    from atum_private.company_agent_rooms r
    where r.agent = p_agent and r.room_id is not null
      and (
        r.status = 'open'
        or (p_include_pending and r.status = 'pending')
      )
      and (
        r.kind = 'channel'
        or (
          r.kind = 'dm'
          and not atum_private.company_rollout_is_held(r.company, r.member)
          and exists (
            select 1 from atum_private.company_memberships cm
            join atum.principals h on h.id = cm.member and h.kind = 'human' and h.state = 'active'
            where cm.company = r.company and cm.member = r.member and cm.state = 'active'
              and cm.admission_epoch = r.admission_epoch
          )
        )
      )
  ) allowed
$$;

create function atum_private.company_s2_health_rooms_valid(
  p_agent uuid, p_partition_room text, p_target_room text,
  p_joined text[], p_invites text[]
) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  with allowed as (
    select atum_private.company_s2_allowed_rooms(p_agent, p_partition_room, true) as rooms
  )
  select p_target_room = any(p_joined)
    and atum_private.company_s2_allowed_rooms(p_agent, p_partition_room, false) <@ p_joined
    and (p_joined || p_invites) <@ allowed.rooms
    and allowed.rooms <@ (p_joined || p_invites)
    and not (p_joined && p_invites)
  from allowed
$$;

-- Update company_turn_authority (0655:818-858) for both legacy pair cutovers and S1 multi-room DMs.
select pg_temp.s1_capture('atum_private.company_turn_authority(atum_private.company_turns)', 'replace');
create or replace function atum_private.company_turn_authority(t atum_private.company_turns) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select atum_private.company_s2_audience_live(t.agent)
    and exists (
      select 1 from atum_private.agent_runtime r
      join atum_private.company_runtime_cutovers c on c.agent = r.agent
      where r.agent = t.agent and r.owner = t.company and r.runtime = 'hermes' and r.state = 'active'
        and r.desired = 'running' and r.generation = t.generation and r.computer = t.computer
        and r.incarnation = t.incarnation and c.context_epoch = t.context_epoch
        and (
          c.partition_room = t.room
          or (c.kind = 'company' and t.audience = 'member' and (t.proof ? 'roomKey'))
        )
    )
    and exists (
      select 1 from atum_private.company_ai_agents a where a.company = t.company and a.enabled
        and (
          (t.audience = 'company' and a.agent = t.agent and a.state <> 'attention')
          or (t.audience = 'member' and (not (t.proof ? 'roomKey') or (a.agent = t.agent and a.state <> 'attention')))
        )
    )
    and exists (
      select 1 from atum_private.company_memberships m
      join atum.principals h on h.id = m.member and h.kind = 'human' and h.state = 'active'
      where m.company = t.company and m.member = t.member and m.state = 'active'
        and m.admission_epoch = (t.proof->>'membershipEpoch')::bigint
    )
    and case
      when t.audience = 'company' then exists (
        select 1 from atum_private.company_channel_admissions a
        join atum_private.company_channels ch on ch.company = a.company and ch.id = a.channel
        join atum_private.company_channel_rooms cr on cr.company = ch.company and cr.channel = ch.id
        where a.company = t.company and a.member = t.member and a.channel = (t.proof->>'channelId')::uuid
          and a.state = 'active' and a.membership_epoch = (t.proof->>'membershipEpoch')::bigint
          and a.generation = (t.proof->>'admissionGeneration')::bigint
          and ch.generation = (t.proof->>'channelGeneration')::bigint
          and ch.state = 'active' and ch.visibility = 'public' and ch.system_key = 'default' and cr.room = t.room
      )
      when t.proof ? 'roomKey' then
        atum_private.company_multi_room_eligible(t.company, t.member)
        and exists (
          select 1 from atum_private.company_agent_rooms dm
          where dm.id = (t.proof->>'roomKey')::uuid
            and dm.company = t.company and dm.agent = t.agent and dm.kind = 'dm'
            and dm.status = 'open' and dm.room_id = t.room
            and dm.member = t.member
            and dm.membership_incarnation = (t.proof->>'membershipIncarnation')::uuid
            and dm.admission_epoch = (t.proof->>'membershipEpoch')::bigint
            and dm.room_revision = (t.proof->>'roomRevision')::bigint
            and dm.context_epoch = (t.proof->>'contextEpoch')::bigint
        )
      else exists (
        select 1 from atum_private.company_private_cos_pairs p
        join atum_private.company_private_cos_bindings pb on pb.membership_incarnation = p.membership_incarnation
        where p.membership_incarnation = (t.proof->>'membershipIncarnation')::uuid and p.state = 'ready'
          and p.member = t.member and p.membership_epoch = (t.proof->>'membershipEpoch')::bigint
          and pb.agent = t.agent and pb.room = t.room
      )
    end
$$;

-- Update company_turn_readers (0655:1110-1166) to resolve actual room scope (channel vs legacy pair
-- vs multi-room shared-bot DM with memberPrincipal, membershipEpoch, roomKey, roomRevision,
-- runtimeGeneration, and contextEpoch).
select pg_temp.s1_capture('atum.company_turn_readers(text,text)', 'replace');
create or replace function atum.company_turn_readers(p_credential text, p_room text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  b jsonb;
  c atum_private.company_runtime_cutovers;
  dm atum_private.company_agent_rooms;
  v_agent_user text;
  result jsonb;
begin
  b := atum.company_host_binding(p_credential);
  select * into c from atum_private.company_runtime_cutovers where agent = (b->>'agent')::uuid and state = 'serving';
  if not found then raise exception 'matrix_denied'; end if;
  select m.matrix_user into strict v_agent_user from atum.matrix_agents m where m.owner = c.company and m.principal = c.agent;

  -- Legacy single-pair cutover: exact 0655 v1 behavior.
  if c.kind = 'member' then
    if p_room is distinct from c.partition_room then raise exception 'matrix_denied'; end if;
    select jsonb_build_object('schemaVersion', 1, 'audience', 'member', 'room', c.partition_room,
        'agentUserId', v_agent_user, 'memberUserId', hu.matrix_user, 'historyVisibility', 'joined',
        'joinRule', 'invite', 'roomType', 'io.atum.assistant',
        'pairState', jsonb_build_object('v', 1, 'classification', 'company_private_cos', 'companyId', j.company,
          'membershipIncarnation', j.membership_incarnation, 'executorId', j.executor, 'attemptId', j.request))
      into result
      from atum_private.company_private_cos_identity_jobs j
      join atum_private.company_workspaces w on w.principal = j.company
      join atum.principal_identities i on i.principal = j.member and i.issuer = w.issuer
      join atum_private.human_matrix_users hu on hu.principal = i.principal and hu.issuer = i.issuer and hu.mas_user = i.subject
      where j.membership_incarnation = c.membership_incarnation and j.agent = c.agent;
    if result is null then raise exception 'matrix_denied'; end if;
    return result;
  end if;

  -- Shared company bot: default channel room -> exact 0655 v1 channel reader shape.
  if p_room = c.partition_room then
    if atum_private.company_project_reader_ready_room(c.company, c.partition_channel) is distinct from p_room then
      raise exception 'matrix_denied';
    end if;
    select jsonb_build_object('schemaVersion', 1, 'audience', 'company', 'room', c.partition_room,
        'channelId', c.partition_channel, 'agentUserId', v_agent_user, 'historyVisibility', 'shared',
        'managerUserId', (select mg.matrix_user from atum_private.company_channel_manager mg
          join atum_private.company_channel_rooms cr on cr.company = c.company and cr.channel = c.partition_channel
          where mg.singleton and mg.assignment_state = 'active' and mg.assignment_epoch = cr.reconciled_manager_epoch),
        'memberUserIds', coalesce((select jsonb_agg(hu.matrix_user order by hu.matrix_user)
          from unnest(atum_private.company_channel_expected_members(c.company, c.partition_channel)) e(member)
          join atum_private.company_workspaces w on w.principal = c.company
          join atum.principal_identities i on i.principal = e.member and i.issuer = w.issuer
          join atum_private.human_matrix_users hu on hu.principal = i.principal and hu.issuer = i.issuer
            and hu.mas_user = i.subject), '[]'::jsonb),
        'serviceUserIds', coalesce((select jsonb_agg(o.user_id order by o.user_id)
          from atum_private.company_ai_service_observations o
          join atum.principals p on p.id = o.principal and p.state = 'active'
          where o.company = c.company and o.channel = c.partition_channel and o.membership = 'join'
            and o.kind = 'project_reader' and o.room = c.partition_room
            and exists (select 1 from atum_private.company_project_reader_memberships rm
              join atum_private.company_project_readers pr on pr.executor = rm.reader
              join atum_private.company_project_sources ps on ps.id = rm.source and ps.company = rm.company
                and ps.project = rm.project
              where rm.company = c.company and rm.channel = c.partition_channel and pr.principal = o.principal
                and rm.desired and ps.state = 'active')), '[]'::jsonb))
      into result;
    if result is null or result->>'managerUserId' is null then raise exception 'matrix_denied'; end if;
    return result;
  end if;

  -- Shared company bot: open multi-room DM room -> schemaVersion 2 member reader shape.
  select * into dm from atum_private.company_agent_rooms
    where company = c.company and agent = c.agent and kind = 'dm' and room_id = p_room and status = 'open';
  if not found or dm.executor <> c.executor or not atum_private.company_multi_room_eligible(c.company, dm.member) then
    raise exception 'matrix_denied';
  end if;
  select jsonb_build_object(
      'schemaVersion', 2,
      'audience', 'member',
      'room', dm.room_id,
      'roomKey', dm.id,
      'roomRevision', dm.room_revision,
      'runtimeGeneration', (b->>'generation')::bigint,
      'contextEpoch', dm.context_epoch,
      'agentUserId', v_agent_user,
      'managerUserId', dm.manager_user,
      'memberPrincipal', dm.member,
      'memberUserId', hu.matrix_user,
      'membershipEpoch', dm.admission_epoch,
      'historyVisibility', 'joined',
      'joinRule', 'invite',
      'roomType', 'io.atum.assistant',
      'pairState', jsonb_build_object(
        'v', 1,
        'classification', 'company_private_cos',
        'companyId', dm.company,
        'membershipIncarnation', dm.membership_incarnation,
        'executorId', dm.executor,
        'attemptId', dm.attempt_id
      )
    )
    into result
    from atum_private.company_memberships cm
    join atum.principals h on h.id = cm.member and h.kind = 'human' and h.state = 'active'
    join atum_private.company_workspaces w on w.principal = cm.company and w.retired_at is null
    join atum.principal_identities i on i.principal = cm.member and i.issuer = w.issuer
    join atum_private.human_matrix_users hu on hu.principal = i.principal and hu.issuer = i.issuer and hu.mas_user = i.subject
    where cm.company = dm.company and cm.member = dm.member and cm.state = 'active'
      and cm.admission_epoch = dm.admission_epoch;

  if result is null then raise exception 'matrix_denied'; end if;
  return result;
end $$;

-- Update company_turn (0655:875-1105) for multi-room per-(agent, room) admission, lookup,
-- serialization, and room-scoped DM proof verification.
select pg_temp.s1_capture('atum.company_turn(text,text,text,jsonb,text,jsonb)', 'replace');
create or replace function atum.company_turn(p_credential text, p_room text, p_event text, p_source jsonb, p_phase text,
  p_request jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  b jsonb; c atum_private.company_runtime_cutovers; t atum_private.company_turns;
  dm atum_private.company_agent_rooms;
  open_turn atum_private.company_turns; policy atum_private.company_funding_policy;
  v_agent uuid; v_company uuid; v_member uuid; v_audience text; v_multi_dm boolean := false;
  v_digest text; v_thread text;
  v_proof jsonb; v_epoch bigint; v_refusal text; v_notice text; v_turn uuid; v_hold jsonb; v_funding uuid;
  v_event_at timestamptz; v_used bigint; v_limit bigint; v_index integer; v_count integer; v_payload text;
  now_at timestamptz;
begin
  b := atum.company_host_binding(p_credential);
  v_agent := (b->>'agent')::uuid;
  if v_agent is null or not atum_private.company_s2_cutover_serving(v_agent) then
    return atum.s2_company_turn(p_credential, p_room, p_event, p_source - 'readersProved' - 'originServerTs', p_phase);
  end if;
  v_company := (b->>'companyId')::uuid;
  select * into strict c from atum_private.company_runtime_cutovers where agent = v_agent;
  v_digest := p_request->>'capabilityDigest';
  if (b#>>'{audience,kind}') is null or (b#>>'{audience,kind}') not in ('company', 'member')
    or p_room is null or length(p_room) > 512 or p_room !~ '^![^[:space:]]+$'
    or p_event is null or length(p_event) > 512 or p_event !~ '^\$[^[:space:]]+$'
    or coalesce(p_phase, '') not in ('reserve', 'check', 'settle')
    or jsonb_typeof(p_request) is distinct from 'object' or coalesce(v_digest, '') !~ '^[0-9a-f]{64}$'
    or not coalesce(atum_private.json_keys_exact(p_request, case p_phase
      when 'reserve' then array['capabilityDigest']
      when 'settle' then array['capabilityDigest', 'answered']
      else array['capabilityDigest', 'kind', 'chunkIndex', 'chunkCount', 'payloadDigest'] end), false)
  then
    raise exception 'matrix_denied';
  end if;

  -- Resolve actual room scope (channel vs legacy pair vs multi-room shared-bot DM).
  if c.kind = 'member' then
    if p_room is distinct from c.partition_room then raise exception 'matrix_denied'; end if;
    v_audience := 'member';
    v_multi_dm := false;
  elsif p_room = c.partition_room then
    v_audience := 'company';
    v_multi_dm := false;
  else
    -- Multi-room DM on shared bot. For reserve, require an open DM room; for check/settle, allow
    -- matching an already-recorded turn so settlement completes and check cancels cleanly after closure.
    select * into dm from atum_private.company_agent_rooms
      where company = v_company and agent = v_agent and kind = 'dm' and room_id = p_room;
    if p_phase = 'reserve' then
      if dm.id is null or dm.status <> 'open' or atum_private.company_rollout_is_held(v_company, dm.member) then
        raise exception 'matrix_denied';
      end if;
    elsif dm.id is null and not exists (
      select 1 from atum_private.company_turns tx
      where tx.agent = v_agent and tx.room = p_room and tx.event = p_event and tx.audience = 'member'
    ) then
      raise exception 'matrix_denied';
    end if;
    v_audience := 'member';
    v_multi_dm := true;
  end if;

  if p_phase <> 'settle' and not (p_phase = 'check' and p_source is not distinct from '{"readersProved":false}'::jsonb) then
    if jsonb_typeof(p_source) is distinct from 'object'
      or jsonb_typeof(p_source->'readersProved') is distinct from 'boolean'
      or not atum_private.json_uuid(p_source->'memberPrincipal')
      or atum_private.json_int(p_source->'originServerTs', 0, 9007199254740991) is null
    then
      raise exception 'matrix_denied';
    end if;
    if v_audience = 'company' then
      if not coalesce(atum_private.json_keys_exact(p_source, array[
          'channelId', 'memberPrincipal', 'admissionGeneration', 'channelGeneration',
          'threadRootEventId', 'readersProved', 'originServerTs']), false)
        or not atum_private.json_uuid(p_source->'channelId')
        or (p_phase = 'reserve' and (p_source->>'channelId')::uuid is distinct from c.partition_channel)
        or atum_private.json_int(p_source->'admissionGeneration', 0, 9007199254740991) is null
        or atum_private.json_int(p_source->'channelGeneration', 0, 9007199254740991) is null
        or length(p_source->>'threadRootEventId') > 512
        or coalesce(p_source->>'threadRootEventId', '') !~ '^\$[^[:space:]]+$'
      then
        raise exception 'matrix_denied';
      end if;
      v_member := (p_source->>'memberPrincipal')::uuid;
      v_thread := p_source->>'threadRootEventId';
    elsif not v_multi_dm then
      if not coalesce(atum_private.json_keys_exact(p_source, array['memberPrincipal', 'readersProved', 'originServerTs']), false) then
        raise exception 'matrix_denied';
      end if;
      v_member := (p_source->>'memberPrincipal')::uuid;
      if p_phase = 'reserve' and v_member is distinct from (b->>'memberPrincipal')::uuid then
        raise exception 'matrix_denied';
      end if;
    else
      if not (
          coalesce(atum_private.json_keys_exact(p_source, array[
            'memberPrincipal', 'readersProved', 'originServerTs', 'roomKey', 'roomRevision', 'contextEpoch', 'membershipEpoch']), false)
          and atum_private.json_uuid(p_source->'roomKey')
          and atum_private.json_int(p_source->'membershipEpoch', 1, 9007199254740991) is not null
          and atum_private.json_int(p_source->'roomRevision', 1, 9007199254740991) is not null
          and atum_private.json_int(p_source->'contextEpoch', 1, 9007199254740991) is not null
      ) then
        raise exception 'matrix_denied';
      end if;
      v_member := (p_source->>'memberPrincipal')::uuid;
    end if;
  end if;

  if p_phase = 'reserve' then
    perform 1 from atum_private.company_s2_policy where company = v_company for share;
    select * into strict c from atum_private.company_runtime_cutovers where agent = v_agent for share;
    if not atum_private.company_s2_audience_live(v_agent) then
      raise exception 'matrix_denied';
    end if;

    if v_audience = 'company' then
      if c.partition_room is distinct from p_room then raise exception 'matrix_denied'; end if;
      select m.admission_epoch into v_epoch from atum_private.company_memberships m
        join atum.principals h on h.id = m.member and h.kind = 'human' and h.state = 'active'
        join atum_private.company_channel_admissions a on a.company = m.company and a.member = m.member
        join atum_private.company_channels ch on ch.company = a.company and ch.id = a.channel
        join atum_private.company_channel_rooms cr on cr.company = ch.company and cr.channel = ch.id and cr.room = p_room
        where m.company = v_company and m.member = v_member and m.state = 'active'
          and a.channel = c.partition_channel and a.state = 'active' and a.membership_epoch = m.admission_epoch
          and a.generation = (p_source->>'admissionGeneration')::bigint
          and ch.generation = (p_source->>'channelGeneration')::bigint
          and ch.state = 'active' and ch.visibility = 'public' and ch.system_key = 'default'
        for share of m, h, a, ch, cr;
      if not found or atum_private.company_project_reader_ready_room(v_company, c.partition_channel) is distinct from p_room then
        raise exception 'matrix_denied';
      end if;
      v_proof := (p_source - 'readersProved' - 'originServerTs') || jsonb_build_object('membershipEpoch', v_epoch);
    elsif not v_multi_dm then
      if c.partition_room is distinct from p_room then raise exception 'matrix_denied'; end if;
      v_epoch := (b->>'membershipEpoch')::bigint;
      v_proof := jsonb_build_object('memberPrincipal', v_member, 'membershipEpoch', v_epoch,
        'membershipIncarnation', b->>'membershipIncarnation');
    else
      -- Lock DM room and member row for share, recheck active membership/epoch and non-held state.
      select * into dm from atum_private.company_agent_rooms
        where company = v_company and agent = v_agent and kind = 'dm' and room_id = p_room and status = 'open'
        for share;
      if not found or dm.member is distinct from v_member
        or dm.executor <> c.executor or not atum_private.company_multi_room_eligible(v_company, dm.member)
        or (p_source ? 'roomKey' and (
          (p_source->>'membershipEpoch')::bigint is distinct from dm.admission_epoch
          or (p_source->>'roomKey')::uuid is distinct from dm.id
          or (p_source->>'roomRevision')::bigint is distinct from dm.room_revision
          or (p_source->>'contextEpoch')::bigint is distinct from dm.context_epoch
        ))
      then
        raise exception 'matrix_denied';
      end if;
      select m.admission_epoch into v_epoch from atum_private.company_memberships m
        join atum.principals h on h.id = m.member and h.kind = 'human' and h.state = 'active'
        where m.company = v_company and m.member = dm.member and m.state = 'active'
          and m.admission_epoch = dm.admission_epoch
        for share of m, h;
      if not found then raise exception 'matrix_denied'; end if;
      v_proof := jsonb_build_object(
        'memberPrincipal', dm.member,
        'membershipEpoch', dm.admission_epoch,
        'membershipIncarnation', dm.membership_incarnation,
        'roomKey', dm.id,
        'roomRevision', dm.room_revision,
        'contextEpoch', dm.context_epoch
      );
    end if;

    v_event_at := to_timestamp((p_source->>'originServerTs')::numeric / 1000);
    if (p_source->>'readersProved')::boolean is not true
      or not exists (select 1 from atum_private.company_s2_health h
        join atum_private.company_s2_release rel on rel.plugin_revision = h.plugin_revision
        where h.agent = v_agent and h.healthy and h.image_label
          and h.generation = (b->>'generation')::bigint and h.computer = (b->>'computer')::uuid
          and h.incarnation = (b->>'incarnation')::uuid
          and h.reported_at > clock_timestamp() - interval '180 seconds'
          and atum_private.company_s2_health_rooms_valid(v_agent, c.partition_room, p_room, h.joined_rooms, h.pending_invites))
    then
      raise exception 'matrix_denied';
    end if;

    -- Per-(agent, room) reserve lock so channel + DM A + DM B do not falsely serialize each other.
    perform pg_advisory_xact_lock(hashtextextended('company-turn-reserve:' || v_agent::text || ':' || p_room, 655));
    select * into t from atum_private.company_turns where agent = v_agent and room = p_room and event = p_event for update;
    if found then
      if t.capability_digest <> v_digest then return jsonb_build_object('state', 'duplicate'); end if;
      return case when t.admitted
        then jsonb_strip_nulls(jsonb_build_object('state', 'reserved', 'thread', t.thread))
        else jsonb_build_object('state', t.reserve_state, 'noticeKind', t.notice_kind) end;
    end if;
    if exists (select 1 from atum_private.company_turns x where x.capability_digest = v_digest)
      or v_event_at < clock_timestamp() - interval '180 seconds'
      or v_event_at > clock_timestamp() + interval '5 seconds' then
      raise exception 'matrix_denied';
    end if;

    select * into policy from atum_private.company_funding_policy where company = v_company for update;
    v_refusal := case
      when policy.company is null or not policy.enabled or policy.task_limit <= 0
        or policy.company_daily_limit_micro_protons is null or policy.requester_daily_limit_micro_protons is null
        or not exists (select 1 from atum_private.company_s2_policy sp where sp.company = v_company
          and sp.model_alias = atum_private.company_s2_model_alias(v_company)) then 'policy_refused'
      when exists (select 1 from atum_private.hermes_payer_stops ps where ps.payer = v_company) then 'payer_stopped'
      end;
    if v_refusal is null and not atum_private.company_daily_budget_available(v_company, v_member, policy.task_limit) then
      v_refusal := 'daily_limit';
    end if;
    if v_refusal is null and v_audience = 'member' then
      select u.requester_used into v_used from atum_private.company_funding_usage_0395(v_company, v_member) u;
      select coalesce((select al.allowance_micro_protons from atum_private.company_private_cos_allowances al
          where al.company = v_company and al.member = v_member),
        policy.requester_daily_limit_micro_protons, policy.company_daily_limit_micro_protons, policy.task_limit)
        into v_limit;
      if v_used + policy.task_limit > v_limit then v_refusal := 'daily_limit'; end if;
    end if;
    -- One open turn per (agent, room) — simultaneous turns in different rooms do not cause false busy.
    select * into open_turn from atum_private.company_turns where agent = v_agent and room = p_room and state = 'open' for update;
    if found then open_turn := atum_private.company_turn_touch(open_turn.id); end if;
    if c.restart_pending_at is not null or open_turn.state = 'open' then v_refusal := 'busy'; end if;
    v_turn := gen_random_uuid();
    if v_refusal is null then
      begin
        v_hold := ledger._hold(v_company, policy.task_limit, 'usage', 'hermes-company-turn:' || v_turn::text || ':reserve',
          atum_private.company_ledger_accounts(v_company));
      exception when raise_exception then
        if sqlerrm = 'ledger_insufficient_protons' then v_refusal := 'insufficient_funds'; else raise; end if;
      end;
    end if;
    now_at := clock_timestamp();
    if v_refusal is not null then
      v_notice := case when v_refusal in ('policy_refused', 'payer_stopped') then 'unavailable' else v_refusal end;
      insert into atum_private.company_turns(id, company, agent, room, event, audience, member, proof, thread,
          generation, computer, incarnation, context_epoch, capability_digest, reserve_state, admitted,
          disposition, notice_kind, window_expires_at)
        values (v_turn, v_company, v_agent, p_room, p_event, v_audience, v_member, v_proof, v_thread,
          (b->>'generation')::bigint, (b->>'computer')::uuid, (b->>'incarnation')::uuid, c.context_epoch, v_digest,
          v_refusal, false, 'notice', v_notice, now_at + interval '60 seconds');
      return jsonb_build_object('state', v_refusal, 'noticeKind', v_notice);
    end if;
    insert into atum_private.company_funding_reservations(company, funding_revision, ceiling, hold, scope_kind,
        requester, agent, model_ceiling, compute_seconds)
      values (v_company, policy.revision, policy.task_limit, (v_hold->>'hold')::uuid, 'native_turn', v_member,
        v_agent, policy.task_limit, 1)
      returning id into v_funding;
    insert into atum_private.company_turns(id, company, agent, room, event, audience, member, proof, thread,
        generation, computer, incarnation, context_epoch, capability_digest, reserve_state, admitted, state, hold,
        funding_reservation, ceiling, policy_revision, expires_at, disposition)
      values (v_turn, v_company, v_agent, p_room, p_event, v_audience, v_member, v_proof, v_thread,
        (b->>'generation')::bigint, (b->>'computer')::uuid, (b->>'incarnation')::uuid, c.context_epoch, v_digest,
        'reserved', true, 'open', (v_hold->>'hold')::uuid, v_funding, policy.task_limit, policy.revision,
        now_at + interval '10 minutes', 'pending');
    return jsonb_strip_nulls(jsonb_build_object('state', 'reserved', 'thread', v_thread));
  end if;

  select * into t from atum_private.company_turns where agent = v_agent and room = p_room and event = p_event for update;
  if not found then raise exception 'matrix_denied'; end if;
  if t.capability_digest <> v_digest then return jsonb_build_object('state', 'closed'); end if;
  t := atum_private.company_turn_touch(t.id);
  now_at := clock_timestamp();

  if p_phase = 'settle' then
    if jsonb_typeof(p_request->'answered') is distinct from 'boolean' then raise exception 'matrix_denied'; end if;
    if v_multi_dm and t.disposition in ('pending','reply','notice')
      and atum_private.company_turn_authority(t) is not true then
      perform atum_private.company_turns_close_room(t.agent, t.room, 'authority_lost');
      select * into strict t from atum_private.company_turns where id = t.id;
    end if;
    if t.admitted and t.disposition = 'pending' then
      perform atum_private.company_turn_begin_close(t.id, 'settled');
      if (p_request->>'answered')::boolean then
        update atum_private.company_turns set disposition = 'reply', window_expires_at = now_at + interval '120 seconds',
          updated_at = now_at where id = t.id;
      else
        update atum_private.company_turns set disposition = 'notice', notice_kind = 'interrupted',
          window_expires_at = now_at + interval '60 seconds', updated_at = now_at where id = t.id;
      end if;
      t := atum_private.company_turn_finish(t.id);
    end if;
    return case t.disposition
      when 'reply' then jsonb_build_object('state', 'settled', 'publication', 'reply')
      when 'notice' then jsonb_build_object('state', 'settled', 'publication', 'notice', 'noticeKind', t.notice_kind)
      else jsonb_build_object('state', 'settled', 'publication', 'none') end;
  end if;

  v_index := atum_private.json_int(p_request->'chunkIndex', 0, 255);
  v_count := atum_private.json_int(p_request->'chunkCount', 1, 256);
  v_payload := p_request->>'payloadDigest';
  if coalesce(p_request->>'kind', '') not in ('reply', 'notice') or v_index is null or v_count is null
    or v_index >= v_count or coalesce(v_payload, '') !~ '^[0-9a-f]{64}$' then
    raise exception 'matrix_denied';
  end if;
  if t.disposition is distinct from p_request->>'kind' or t.window_expires_at <= now_at then
    return jsonb_build_object('state', 'closed');
  end if;
  if (p_source->>'readersProved')::boolean is not true or v_member is distinct from t.member
    or (v_audience = 'company' and (p_source - 'readersProved' - 'originServerTs')
      is distinct from (t.proof - 'membershipEpoch'))
    or (v_multi_dm and p_source ? 'roomKey' and (
      (p_source->>'membershipEpoch')::bigint is distinct from (t.proof->>'membershipEpoch')::bigint
      or (p_source->>'roomKey')::uuid is distinct from (t.proof->>'roomKey')::uuid
      or (p_source->>'roomRevision')::bigint is distinct from (t.proof->>'roomRevision')::bigint
      or (p_source->>'contextEpoch')::bigint is distinct from (t.proof->>'contextEpoch')::bigint
    ))
    or not atum_private.company_turn_room_proved(t) or not atum_private.company_turn_authority(t)
  then
    perform atum_private.company_turn_begin_close(t.id, 'authority_lost');
    update atum_private.company_turns set disposition = 'cancelled', window_expires_at = null,
      cancel_reason = 'check_proof_failed', updated_at = now_at where id = t.id;
    return jsonb_build_object('state', 'closed');
  end if;
  if t.disposition = 'notice' and (v_count <> 1 or not exists (select 1 from atum_private.company_turn_notice_lines l
      where l.payload_digest = v_payload and l.notice_kind = t.notice_kind)) then
    return jsonb_build_object('state', 'closed');
  end if;
  if t.chunk_count is null then
    if v_index <> 0 then return jsonb_build_object('state', 'closed'); end if;
    update atum_private.company_turns set chunk_count = v_count, chunk_digests = array[v_payload], updated_at = now_at
      where id = t.id;
  elsif v_count <> t.chunk_count then
    return jsonb_build_object('state', 'closed');
  elsif v_index < cardinality(t.chunk_digests) then
    if t.chunk_digests[v_index + 1] <> v_payload then return jsonb_build_object('state', 'closed'); end if;
  elsif v_index = cardinality(t.chunk_digests) then
    update atum_private.company_turns set chunk_digests = chunk_digests || v_payload, updated_at = now_at where id = t.id;
  else
    return jsonb_build_object('state', 'closed');
  end if;
  return jsonb_strip_nulls(jsonb_build_object('state', 'checked', 'thread', t.thread));
end $$;

-- Membership and context can change between model allocation and dispatch. Preserve the
-- original dispatch mark and accounting path, but refuse stale scopes under the turn lock.
do $dispatch$
declare
  ddl text := pg_temp.s1_capture('atum.company_turn_model_dispatched(uuid,text)', 'inject');
  marker text := '  update atum_private.company_turn_calls set dispatched_at';
begin
  if cardinality(string_to_array(ddl,marker)) <> 2 then raise exception '0672 dispatch predecessor drift'; end if;
  execute replace(ddl,marker,$guard$
  if r.proof ? 'roomKey' and atum_private.company_turn_authority(r) is not true then
    perform atum_private.company_turns_close_room(r.agent,r.room,'authority_lost');
    return jsonb_build_object('state','denied','reason','turn_closed');
  end if;
$guard$ || marker);
end $dispatch$;

-- Keep channel board tasks restricted strictly to channel proofs (never DM turns).
select pg_temp.s1_capture('atum_private.company_s2_owner_turn_current(jsonb,jsonb,jsonb)', 'replace');
create or replace function atum_private.company_s2_owner_turn_current(p_binding jsonb, p_source jsonb, p_verified jsonb)
returns boolean
language sql security definer set search_path = pg_catalog, pg_temp as $$
  select case when atum_private.company_s2_cutover_serving((p_binding->>'agent')::uuid) then
      exists (select 1 from atum_private.company_turns t
        where t.agent = (p_binding->>'agent')::uuid and t.company = (p_binding->>'payer')::uuid
          and t.audience = 'company'
          and t.room = p_source->>'room' and t.event = p_source->>'event'
          and t.admitted and t.state = 'open' and t.expires_at > clock_timestamp()
          and t.capability_digest = p_verified->>'capabilityDigest'
          and t.member::text = p_verified->>'memberPrincipal'
          and atum_private.company_turn_authority(t))
    else not exists (select 1 from atum_private.s2_company_turn_tariffs
        where agent = (p_binding->>'agent')::uuid)
      or atum_private.s2_company_board_turn_current(p_binding, p_source, p_verified) end
$$;

-- Update company_s2_state and company_s2_health_report (0655:1982-2050) to compare complete
-- joined/invited room sets against allowed phases and refuse overflow/truncation instead of
-- silently truncating at 256 and declaring healthy.
select pg_temp.s1_capture('atum_private.company_s2_state(atum_private.company_ai_agents,atum_private.company_runtime_cutovers)', 'replace');
create or replace function atum_private.company_s2_state(a atum_private.company_ai_agents, c atum_private.company_runtime_cutovers)
returns text
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  with allowed as (
    select atum_private.company_s2_allowed_rooms(a.agent, c.partition_room, true) as rooms
  )
  select case
    when not a.enabled then 'paused'
    when a.state = 'attention'
      or (c.state = 'serving' and h.agent is not null and (not h.healthy
        or exists (select 1 from unnest(h.joined_rooms) x(room) where not (x.room = any(allowed.rooms)))
        or exists (select 1 from unnest(h.pending_invites) x(room) where not (x.room = any(allowed.rooms))))) then 'attention'
    when c.state = 'serving' and atum_private.company_s2_audience_live(a.agent) and c.restart_pending_at is null
      and h.agent is not null and h.healthy and h.image_label
      and atum_private.company_s2_health_rooms_valid(a.agent,c.partition_room,c.partition_room,h.joined_rooms,h.pending_invites)
      and h.reported_at > clock_timestamp() - interval '180 seconds'
      and exists (select 1 from atum_private.agent_runtime r where r.agent = a.agent and r.runtime = 'hermes'
        and r.state = 'active' and r.desired = 'running' and r.generation = h.generation
        and r.computer = h.computer and r.incarnation = h.incarnation)
      and exists (select 1 from atum_private.company_s2_release rel where rel.plugin_revision = h.plugin_revision)
      then 'ready'
    else 'preparing' end
  from allowed left join atum_private.company_s2_health h on h.agent = a.agent
$$;

select pg_temp.s1_capture('atum.company_s2_health_report(text,jsonb)', 'replace');
create or replace function atum.company_s2_health_report(p_credential text, p_report jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  b jsonb; c atum_private.company_runtime_cutovers; v_agent uuid; v_started timestamptz;
  v_joined text[]; v_invites text[]; v_allowed text[]; v_outside boolean;
  v_schema text; v_cap integer;
begin
  b := atum.company_host_binding(p_credential);
  v_agent := (b->>'agent')::uuid;
  if not atum_private.company_s2_cutover_serving(v_agent) then raise exception 'matrix_denied'; end if;
  if p_report is null or jsonb_typeof(p_report) <> 'object' then raise exception 'matrix_invalid'; end if;

  v_schema := p_report->>'schemaVersion';
  if p_report->'schemaVersion' = '1'::jsonb then
    if not coalesce(atum_private.json_keys_exact(p_report, array['schemaVersion', 'healthy',
        'pluginRevision', 'imageLabel', 'joinedRooms', 'pendingInvites', 'containerStartedAt']), false) then
      raise exception 'matrix_invalid';
    end if;
    v_cap := 256;
  elsif p_report->'schemaVersion' = '2'::jsonb then
    if not coalesce(atum_private.json_keys_exact(p_report, array['schemaVersion', 'complete', 'healthy',
        'pluginRevision', 'imageLabel', 'joinedRooms', 'pendingInvites', 'containerStartedAt']), false)
      or p_report->'complete' is distinct from 'true'::jsonb
    then
      raise exception 'matrix_invalid';
    end if;
    v_cap := 4096;
  else
    raise exception 'matrix_invalid';
  end if;

  if jsonb_typeof(p_report->'healthy') <> 'boolean'
    or jsonb_typeof(p_report->'imageLabel') <> 'boolean'
    or jsonb_typeof(p_report->'pluginRevision') <> 'string'
    or length(p_report->>'pluginRevision') not between 1 and 200
    or jsonb_typeof(p_report->'joinedRooms') <> 'array'
    or jsonb_typeof(p_report->'pendingInvites') <> 'array'
    or jsonb_array_length(p_report->'joinedRooms') > v_cap
    or jsonb_array_length(p_report->'pendingInvites') > v_cap
    or jsonb_typeof(p_report->'containerStartedAt') <> 'string'
    or exists (select 1 from jsonb_array_elements((p_report->'joinedRooms') || (p_report->'pendingInvites')) e(v)
      where jsonb_typeof(e.v) <> 'string' or length(e.v #>> '{}') > 512 or (e.v #>> '{}') !~ '^![^[:space:]]+$')
  then
    raise exception 'matrix_invalid';
  end if;
  begin
    v_started := (p_report->>'containerStartedAt')::timestamptz;
  exception when others then raise exception 'matrix_invalid';
  end;

  select * into strict c from atum_private.company_runtime_cutovers where agent = v_agent for update;
  v_allowed := atum_private.company_s2_allowed_rooms(v_agent, c.partition_room, true);
  -- A v1 list exactly at its truncation limit cannot prove completeness.
  if cardinality(v_allowed) > v_cap or (v_schema = '1' and (
    jsonb_array_length(p_report->'joinedRooms') >= 256 or jsonb_array_length(p_report->'pendingInvites') >= 256
  )) then
    raise exception 'matrix_invalid' using detail = 'health_room_overflow';
  end if;

  select coalesce(array_agg(e.v #>> '{}' order by 1), '{}') into v_joined from jsonb_array_elements(p_report->'joinedRooms') e(v);
  select coalesce(array_agg(e.v #>> '{}' order by 1), '{}') into v_invites from jsonb_array_elements(p_report->'pendingInvites') e(v);

  if cardinality(v_joined || v_invites) <> (select count(distinct room) from unnest(v_joined || v_invites) x(room)) then
    raise exception 'matrix_invalid';
  end if;

  insert into atum_private.company_s2_health(agent, generation, computer, incarnation, healthy, plugin_revision,
      image_label, joined_rooms, pending_invites, container_started_at)
    values (v_agent, (b->>'generation')::bigint, (b->>'computer')::uuid, (b->>'incarnation')::uuid,
      (p_report->>'healthy')::boolean, p_report->>'pluginRevision', (p_report->>'imageLabel')::boolean,
      v_joined, v_invites, v_started)
  on conflict (agent) do update set generation = excluded.generation, computer = excluded.computer,
    incarnation = excluded.incarnation, healthy = excluded.healthy, plugin_revision = excluded.plugin_revision,
    image_label = excluded.image_label, joined_rooms = excluded.joined_rooms,
    pending_invites = excluded.pending_invites, container_started_at = excluded.container_started_at,
    reported_at = clock_timestamp();

  v_outside := not (v_joined || v_invites) <@ v_allowed
    or v_invites && atum_private.company_s2_allowed_rooms(v_agent, c.partition_room, false);
  if v_outside or (exists (select from atum_private.company_agent_room_manifests where agent=v_agent and admitted_at is not null)
    and not atum_private.company_s2_health_rooms_valid(v_agent,c.partition_room,c.partition_room,v_joined,v_invites)) then
    perform atum_private.company_turns_close(null, v_agent, null, 'partition_breached');
  else
    perform atum_private.company_turns_close(null, v_agent, null, 'container_restarted', v_started);
  end if;
  if c.restart_pending_at is not null and v_started > c.restart_pending_at then
    update atum_private.company_runtime_cutovers set restart_pending_at = null, updated_at = clock_timestamp()
      where agent = v_agent returning * into c;
  end if;
  return jsonb_build_object('schemaVersion', 1, 'recorded', true, 'restartPending', c.restart_pending_at is not null,
    'outsidePartition', v_outside);
end $$;

-- Update reconcile gate and cutover plan to exclude held companies.
select pg_temp.s1_capture('atum.company_s2_reconcile_eligible(uuid,uuid)', 'replace');
create or replace function atum.company_s2_reconcile_eligible(p_controller uuid, p_company uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select p_controller is not null and p_company is not null
    and not atum_private.company_rollout_company_held(p_company)
    and exists (select 1 from atum_private.company_s2_policy p where p.company = p_company)
    and exists (select 1 from atum_private.company_ai_identity_jobs j
      where j.company = p_company and j.controller = p_controller)
$$;

-- Inject hold check into company_runtime_cutover_plan so held companies never enter S2 cutover.
do $cutover_hold$
declare
  v_ddl text := pg_temp.s1_capture('atum.company_runtime_cutover_plan(uuid,uuid)', 'inject');
  v_marker text := 'if p_company is null or p_agent is null then raise exception ''matrix_denied''; end if;';
  v_replace text := v_marker || $hold$
  perform 1 from atum_private.company_workspaces where principal=p_company for share;
  if atum_private.company_rollout_company_held(p_company) or exists (
    select from atum_private.company_private_cos_bindings pb where pb.company=p_company and pb.agent=p_agent
      and atum_private.company_rollout_principal_held(pb.member)
  ) then raise exception 'company_rollout_held' using errcode = '55000'; end if;$hold$;
begin
  if cardinality(string_to_array(v_ddl, v_marker)) is distinct from 2 then
    raise exception '0672 cutover_plan predecessor drift';
  end if;
  execute replace(v_ddl, v_marker, v_replace);
end $cutover_hold$;

-- ── 9. GBrain / Company Memory Isolation Guard (0659) ────────────────────────────────────────
-- M0659:663-715 checks visibility using the binding's memberPrincipal (the human owner on a
-- shared bot). Preserve 0659's atum.host_company_brain body (pinned by 0660's test) and enforce
-- isolation via a BEFORE INSERT trigger on atum_private.company_brain_retrievals PLUS an explicit
-- turn-bound broker RPC (atum.host_company_brain_turn_retrieval):
--   * When a shared bot is admitted, has any multi-room DM history, or has an open
--     DM turn, direct owner-inherited retrieval through host_company_brain is refused
--     (`brain_client_revoked`), withholding the owner's grant from DMs and unproved channel readers.
--   * Re-enabling retrieval on a multi-room shared bot requires calling the turn-bound broker with
--     an active, open, proved CHANNEL (`audience = 'company'`) turn capabilityDigest, checking
--     wave_a_doc_visible for EVERY actual expected channel reader, file revision, and restriction epoch.
create table atum_private.company_agent_room_brain_ctx (
  txid bigint primary key,
  agent uuid not null,
  company uuid not null,
  turn_id uuid not null
);
alter table atum_private.company_agent_room_brain_ctx enable row level security;
revoke all on table atum_private.company_agent_room_brain_ctx
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

create function atum_private.company_brain_multi_room_guard() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if exists (
    select 1 from atum_private.company_runtime_cutovers c
    where c.agent = new.agent and c.company = new.company and c.kind = 'company'
  ) and (
    exists (
      select 1 from atum_private.company_agent_room_manifests mf
      where mf.company=new.company and mf.agent=new.agent and mf.admitted_at is not null
    )
    or exists (
      select 1 from atum_private.company_agent_rooms r
      where r.company = new.company and r.agent = new.agent and r.kind = 'dm'
    )
    or exists (
      select 1 from atum_private.company_turns t
      where t.company = new.company and t.agent = new.agent and t.audience = 'member' and t.state = 'open'
    )
  ) then
    if not exists (
      select 1 from atum_private.company_agent_room_brain_ctx ctx
      join atum_private.company_turns t on t.id = ctx.turn_id
      where ctx.txid = txid_current()
        and ctx.agent = new.agent and ctx.company = new.company
        and t.audience = 'company' and t.admitted and t.state = 'open'
        and t.expires_at > clock_timestamp()
        and atum_private.company_turn_room_proved(t)
        and atum_private.company_turn_authority(t)
    ) then
      raise exception 'brain_client_revoked';
    end if;
  end if;
  return new;
end $$;

create trigger a0_company_brain_multi_room_guard
  before insert on atum_private.company_brain_retrievals
  for each row execute function atum_private.company_brain_multi_room_guard();

create function atum.host_company_brain_turn_retrieval(
  p_computer uuid, p_incarnation uuid, p_digest text,
  p_company uuid, p_capability_digest text, p_input jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_rows jsonb;
  i atum_private.company_brain_instances;
  w jsonb;
  v_agent uuid;
  b jsonb;
  t atum_private.company_turns;
  v_ctx bigint;
  v_released jsonb;
begin
  v_rows := atum.agent_runtime_host_snapshot(p_computer, p_incarnation, p_digest);
  if p_company is null or coalesce(p_capability_digest, '') !~ '^[0-9a-f]{64}$'
    or p_input is null or jsonb_typeof(p_input) <> 'object' then
    raise exception 'runtime_invalid';
  end if;
  perform set_config('synchronous_commit', 'on', true);
  select * into i from atum_private.company_brain_instances where company = p_company for share;
  if i.computer is distinct from p_computer or i.state <> 'active'
    or not exists (select 1 from atum_private.company_s2_policy where company = p_company and brain)
    or i.binding_generation is distinct from (p_input->>'bindingGeneration')::bigint then
    raise exception 'brain_binding_changed';
  end if;
  w := p_input->'binding';
  v_agent := (w->>'agent')::uuid;
  if not atum_private.company_multi_room_eligible(p_company, null)
    or w->>'computer' is distinct from p_computer::text or w->>'incarnation' is distinct from p_incarnation::text
    or not atum_private.company_s2_cutover_serving(v_agent) then
    raise exception 'brain_client_revoked';
  end if;
  begin
    b := atum_private.company_host_agent_binding(v_agent);
  exception when raise_exception then
    if sqlerrm = 'matrix_denied' then raise exception 'brain_client_revoked'; end if;
    raise;
  end;
  if (b->>'owner', b->>'agent', b->>'computer', b->>'incarnation', (b->>'generation')::bigint,
      b#>>'{audience,kind}', b#>>'{audience,id}', b->>'membershipIncarnation')
     is distinct from
     (p_company::text, w->>'agent', p_computer::text, p_incarnation::text, (w->>'generation')::bigint,
      w->>'audience', w->>'audienceId', w->>'membershipIncarnation')
     or b#>>'{audience,kind}' is distinct from 'company'
  then
    raise exception 'brain_client_revoked';
  end if;
  if i.restriction_epoch is distinct from (p_input->>'restrictionEpoch')::bigint then
    raise exception 'restriction_epoch_mismatch';
  end if;
  if i.observed_at is null or i.observed_at < clock_timestamp() - interval '180 seconds' then
    raise exception 'manifest_stale';
  end if;
  if exists (select 1 from atum_private.company_brain_context_resets r where r.agent = v_agent) then
    raise exception 'context_reset_pending';
  end if;

  -- Require an active, open, proved CHANNEL turn (NEVER a DM turn!).
  select * into t from atum_private.company_turns
    where company = p_company and agent = v_agent and audience = 'company'
      and admitted and state = 'open' and expires_at > clock_timestamp()
      and capability_digest = p_capability_digest
      and room = p_input->>'room'
    for share;
  if not found or not atum_private.company_turn_room_proved(t) or not atum_private.company_turn_authority(t) then
    raise exception 'brain_client_revoked';
  end if;

  select c.context_epoch into v_ctx from atum_private.company_runtime_cutovers c where c.agent = v_agent;
  insert into atum_private.company_agent_room_brain_ctx(txid, agent, company, turn_id)
    values (txid_current(), v_agent, p_company, t.id)
    on conflict (txid) do update set agent = excluded.agent, company = excluded.company, turn_id = excluded.turn_id;

  -- Verify wave_a_doc_visible for EVERY actual expected channel reader (never just owner!).
  with hit as (
    select (h->>'fileId')::uuid file_id, (h->>'revision')::bigint revision,
           h->>'sha256' sha256, (h->>'indexRevision')::bigint index_revision
    from jsonb_array_elements(p_input->'hits') h
  ), ok as (
    select hit.* from hit join atum_private.company_brain_files f
      on f.company = p_company and f.file_id = hit.file_id
     and f.state = 'current' and f.revision = hit.revision and f.sha256 = hit.sha256
     and f.indexed_revision = hit.revision and f.indexed_sha256 = hit.sha256
     and f.index_revision = hit.index_revision
     and exists (
       select 1 from unnest(atum_private.company_channel_expected_members(p_company, (t.proof->>'channelId')::uuid)) em(member)
     )
     and not exists (
       select 1 from unnest(atum_private.company_channel_expected_members(p_company, (t.proof->>'channelId')::uuid)) em(member)
       where atum_private.wave_a_doc_visible(em.member, p_company, '/Shared/' || f.path) is not true
     )
  ), ins as (
    insert into atum_private.company_brain_retrievals
      (agent, company, file_id, revision, index_revision, restriction_epoch, context_epoch, generation,
       computer, incarnation, first_request)
    select v_agent, p_company, file_id, revision, index_revision, i.restriction_epoch, v_ctx,
           (b->>'generation')::bigint, p_computer, p_incarnation, (p_input->>'request')::uuid
    from ok on conflict (agent, file_id, revision, index_revision) do nothing
  )
  select coalesce(jsonb_agg(file_id order by file_id), '[]'::jsonb) into v_released from ok;

  delete from atum_private.company_agent_room_brain_ctx where txid = txid_current();
  return jsonb_build_object('released', v_released);
end $$;

-- ── 10. Departure, Rejoin, Company Retirement & Account-Deletion Erasure ─────────────────────
create function atum_private.company_agent_room_retire_dm(p_room_key uuid, p_reason text) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  dm atum_private.company_agent_rooms;
  v_now timestamptz := statement_timestamp();
  v_del_req uuid;
begin
  select * into dm from atum_private.company_agent_rooms
    where id = p_room_key and kind = 'dm' and status in ('pending', 'open', 'quarantined') for update;
  if not found then return; end if;

  update atum_private.company_agent_rooms
    set status = case when room_id is not null then 'closing' else 'closed' end,
        greeting_state = 'retired',
        retired_at = v_now,
        purge_at = v_now + interval '30 days',
        scope_epoch = scope_epoch + 1,
        context_epoch = context_epoch + 1,
        room_revision = room_revision + 1,
        updated_at = clock_timestamp()
    where id = dm.id
    returning * into dm;

  select r.id into v_del_req
  from atum_private.account_deletion_requests r
  where r.principal = dm.member and r.state = 'in_progress'
  order by r.requested_at desc limit 1;

  insert into atum_private.company_agent_room_erasures(
    room_key, company, agent, member, membership_incarnation, storage_id,
    state, retired_at, purge_at, account_deletion_request
  ) values (
    dm.id, dm.company, dm.agent, dm.member, dm.membership_incarnation, dm.storage_id,
    'scheduled', dm.retired_at, dm.purge_at, v_del_req
  )
  on conflict (room_key) do nothing;

  if dm.room_id is not null then
    perform atum_private.company_turns_close_room(dm.agent, dm.room_id, coalesce(p_reason, 'membership_revoked'));
  end if;
end $$;

-- Same-transaction departure / epoch replacement / company retirement hooks.
-- On member departure: tombstone ONLY that member's DM room incarnation; NEVER revoke or erase
-- the shared company bot!
create function atum_private.company_agent_rooms_on_membership_change() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare r record;
begin
  if tg_op = 'DELETE'
    or (old.state = 'active' and new.state <> 'active')
    or (new.admission_epoch is distinct from old.admission_epoch)
  then
    for r in
      select id from atum_private.company_agent_rooms
      where company = old.company and member = old.member and kind = 'dm' and status in ('pending', 'open', 'quarantined')
      order by id
    loop
      perform atum_private.company_agent_room_retire_dm(r.id, 'membership_revoked');
    end loop;
  end if;
  return null;
end $$;

create trigger z_company_agent_rooms_on_membership_change
  after update of state, admission_epoch or delete on atum_private.company_memberships
  for each row execute function atum_private.company_agent_rooms_on_membership_change();

create function atum_private.company_agent_rooms_on_workspace_retire() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare r record;
begin
  if new.retired_at is not null and old.retired_at is null then
    for r in
      select id, kind from atum_private.company_agent_rooms
      where company = new.principal and status in ('pending', 'open', 'quarantined')
      order by id
    loop
      if r.kind = 'dm' then
        perform atum_private.company_agent_room_retire_dm(r.id, 'company_retired');
      else
        update atum_private.company_agent_rooms
          set status = 'closed', room_revision = room_revision + 1, updated_at = clock_timestamp()
          where id = r.id;
      end if;
    end loop;
  end if;
  return null;
end $$;

create trigger z_company_agent_rooms_on_workspace_retire
  after update of retired_at on atum_private.company_workspaces
  for each row execute function atum_private.company_agent_rooms_on_workspace_retire();

-- Extend account_deletion_scopes (0573) to capture every company_agent_rooms DM incarnation.
alter table atum_private.account_deletion_scopes
  add column agent_rooms uuid[] not null default '{}';

-- No DM can predate 0672. Do not touch any pre-existing deletion scope, including held actors.
-- The principal can become deleting before membership cleanup runs.
create function atum_private.company_agent_rooms_on_deletion() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare r record;
begin
  for r in select id from atum_private.company_agent_rooms
    where kind='dm' and member=new.id and status in ('pending','open','quarantined') order by id
  loop
    perform atum_private.company_agent_room_retire_dm(r.id, 'membership_revoked');
  end loop;
  return null;
end $$;
create trigger z_company_agent_rooms_on_deletion after update of state on atum.principals
  for each row when (new.kind='human' and new.state='deleting' and old.state is distinct from new.state)
  execute function atum_private.company_agent_rooms_on_deletion();

-- Update account_deletion_capture (0573:156-168) to capture agent_rooms alongside private_pairs.
select pg_temp.s1_capture('atum_private.account_deletion_capture()', 'replace');
create or replace function atum_private.account_deletion_capture() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum_private.account_deletion_scopes(
    request, mas_identity_digest, agents, assistants, jobs, private_pairs, agent_rooms
  )
  values (
    new.id,
    (select atum_private.account_deletion_identity_digest(issuer, subject)
     from atum.principal_identities where principal = new.principal and subject = new.mas_subject),
    array(
      select principal from atum.matrix_agents where owner = new.principal and app_id is null
      union select principal from atum.assistants where owner_principal = new.principal and principal is not null
      union select agent from atum_private.agent_runtime where owner = new.principal
    ),
    array(select id from atum.assistants where owner_principal = new.principal),
    array(select job_id from atum_private.agent_jobs where owner = new.principal),
    array(select membership_incarnation from atum_private.company_private_cos_pairs where member = new.principal),
    array(select id from atum_private.company_agent_rooms where kind = 'dm' and member = new.principal)
  );
  return new;
end $$;

-- Determine if a retired DM room is due via an accepted, MAS-confirmed account deletion request
-- using 0586's exact formula: greatest(retired_at, least(purge_at, completes_by - 14 days)).
create function atum_private.account_deletion_agent_room_scheduled_request(p_room_key uuid, p_member uuid) returns uuid
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select r.id
  from atum_private.company_agent_room_erasures e
  join atum_private.account_deletion_requests r on r.principal = e.member
  join atum_private.account_deletion_scopes s on s.request = r.id
  join atum.principals p on p.id = r.principal
  where e.room_key = p_room_key and e.member = p_member
    and (e.room_key = any(s.agent_rooms) or e.account_deletion_request = r.id)
    and p.kind = 'human' and p.state = 'deleting'
    and r.state = 'in_progress' and r.mas_lock_confirmed_at is not null
    and atum_private.account_deletion_cos_due_at(e.retired_at, e.purge_at, r.completes_by) <= clock_timestamp()
  order by r.completes_by asc
  limit 1
$$;

-- Idempotent due claim for DM room erasure (ordinary 30-day purge or MAS-confirmed deletion deadline).
create function atum.company_agent_room_erasure_claim(
  p_worker text, p_limit integer default 50, p_lease_seconds integer default 300
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_limit integer := least(greatest(coalesce(p_limit, 50), 1), 200);
  v_lease integer := least(greatest(coalesce(p_lease_seconds, 300), 30), 3600);
  v_now timestamptz := clock_timestamp();
  v_items jsonb := '[]'::jsonb;
  v_claim uuid;
  v_sched uuid;
  r record;
begin
  if coalesce(length(btrim(p_worker)), 0) not between 1 and 128 then
    raise exception 'matrix_invalid';
  end if;
  for r in
    select e.*, rm.room_id, rm.status as room_status
    from atum_private.company_agent_room_erasures e
    join atum_private.company_agent_rooms rm on rm.id = e.room_key
    where (e.state = 'scheduled' or (e.state = 'claimed' and e.lease_until <= v_now))
      and (
        e.purge_at <= v_now
        or atum_private.account_deletion_agent_room_scheduled_request(e.room_key, e.member) is not null
      )
    order by e.purge_at asc, e.room_key asc
    limit v_limit
    for update of e skip locked
  loop
    v_claim := gen_random_uuid();
    v_sched := atum_private.account_deletion_agent_room_scheduled_request(r.room_key, r.member);
    update atum_private.company_agent_room_erasures
      set state = 'claimed',
          claim_id = v_claim,
          claimed_by = btrim(p_worker),
          claimed_at = v_now,
          lease_until = v_now + make_interval(secs => v_lease),
          account_deletion_request = coalesce(v_sched, account_deletion_request),
          updated_at = v_now
      where room_key = r.room_key;
    v_items := v_items || jsonb_build_array(jsonb_build_object(
      'roomKey', r.room_key,
      'claimId', v_claim,
      'companyId', r.company,
      'agentPrincipal', r.agent,
      'memberPrincipal', r.member,
      'membershipIncarnation', r.membership_incarnation,
      'storageId', r.storage_id,
      'roomId', r.room_id,
      'roomStatus', r.room_status,
      'retiredAt', r.retired_at,
      'purgeAt', r.purge_at,
      'accountDeletionRequest', v_sched
    ));
  end loop;
  return jsonb_build_object('schemaVersion', 1, 'items', v_items);
end $$;

-- Verified completion of DM room erasure across all host placements, WAL/indexes, media, journals,
-- caches, pending sends, Work/provider local state, backups/restores, and bot leave.
create function atum.company_agent_room_erasure_complete(
  p_room_key uuid, p_claim_id uuid, p_evidence jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  e atum_private.company_agent_room_erasures;
  dm atum_private.company_agent_rooms;
  v_now timestamptz := clock_timestamp();
  v_sched uuid;
  v_obs timestamptz;
begin
  if p_room_key is null or p_claim_id is null or p_evidence is null or jsonb_typeof(p_evidence) <> 'object'
    or not coalesce(atum_private.json_keys_exact(p_evidence, array[
      'hostPlacementsVerified', 'walIndexesVerified', 'mediaJournalsCachesVerified',
      'pendingSendsDrained', 'workLocalStateVerified', 'backupsRestoresFenced',
      'botLeftVerified', 'synapseRetentionTracked', 'observedAt'
    ]), false)
    or p_evidence->'hostPlacementsVerified' <> 'true'::jsonb
    or p_evidence->'walIndexesVerified' <> 'true'::jsonb
    or p_evidence->'mediaJournalsCachesVerified' <> 'true'::jsonb
    or p_evidence->'pendingSendsDrained' <> 'true'::jsonb
    or p_evidence->'workLocalStateVerified' <> 'true'::jsonb
    or p_evidence->'backupsRestoresFenced' <> 'true'::jsonb
    or p_evidence->'botLeftVerified' <> 'true'::jsonb
    or p_evidence->'synapseRetentionTracked' <> 'true'::jsonb
    or jsonb_typeof(p_evidence->'observedAt') <> 'string'
  then
    raise exception 'matrix_invalid';
  end if;
  begin
    v_obs := (p_evidence->>'observedAt')::timestamptz;
  exception when others then raise exception 'matrix_invalid';
  end;

  select * into e from atum_private.company_agent_room_erasures where room_key = p_room_key for update;
  if not found then raise exception 'matrix_denied'; end if;
  if e.state = 'verified_complete' then
    return jsonb_build_object(
      'schemaVersion', 1, 'roomKey', e.room_key, 'state', e.state, 'verifiedAt', e.verified_at
    );
  end if;
  if e.state <> 'claimed' or e.claim_id is distinct from p_claim_id or e.lease_until <= v_now then
    raise exception 'matrix_denied';
  end if;
  if not isfinite(v_obs) or v_obs < e.claimed_at or v_obs > clock_timestamp() then
    raise exception 'matrix_invalid';
  end if;

  v_sched := atum_private.account_deletion_agent_room_scheduled_request(e.room_key, e.member);
  if e.purge_at > v_now and v_sched is null then
    raise exception 'matrix_denied';
  end if;

  select * into dm from atum_private.company_agent_rooms where id = e.room_key for update;
  if not found or dm.status not in ('closing', 'closed') then
    raise exception 'matrix_denied';
  end if;

  update atum_private.company_agent_rooms
    set status = 'closed',
        purged_at = v_now,
        purge_evidence = p_evidence,
        account_deletion_scheduled_request = case when e.purge_at > v_now then v_sched else null end,
        room_revision = room_revision + 1,
        updated_at = v_now
    where id = dm.id;

  update atum_private.company_agent_room_erasures
    set state = 'verified_complete',
        claim_id = null,
        claimed_by = null,
        claimed_at = null,
        lease_until = null,
        verified_at = v_now,
        receipt = p_evidence,
        account_deletion_request = coalesce(v_sched, account_deletion_request),
        updated_at = v_now
    where room_key = e.room_key
    returning * into e;

  return jsonb_build_object(
    'schemaVersion', 1, 'roomKey', e.room_key, 'state', e.state, 'verifiedAt', e.verified_at
  );
end $$;

-- Extend S10 account_deletion_erase_principal (0573 + 0586) to require verified completion
-- of every captured or current company_agent_rooms DM incarnation for the deleting member,
-- WITHOUT ever revoking or erasing the shared company bot!
do $s10_erasure$
declare
  v_ddl text := pg_temp.s1_capture('atum_private.account_deletion_erase_principal(uuid,uuid,text)', 'inject');
  v_marker text := ' perform atum_private.account_deletion_operator_retire(p_request,p_operator);';
  v_guard text := $g$ -- 0672: every multi-room DM incarnation of the deleting member must be closed and verified purged.
 if exists(select 1 from unnest(s.agent_rooms) captured(id) where not exists(
   select 1 from atum_private.company_agent_rooms rm where rm.id=captured.id and rm.kind='dm' and rm.member=p)) then
   raise exception 'account_deletion_private_cos_incomplete' using errcode='PT409';
 end if;
 if exists(select 1 from atum_private.company_agent_rooms rm
   where rm.kind='dm' and (rm.member=p or rm.id=any(s.agent_rooms)) and (
     rm.member<>p or rm.status<>'closed' or rm.purged_at is null or rm.purge_evidence is null
     or not exists(select 1 from atum_private.company_agent_room_erasures er
       where er.room_key=rm.id and er.state='verified_complete' and er.verified_at is not null
         and er.receipt is not null
         and (rm.purged_at>=rm.purge_at or rm.account_deletion_scheduled_request=p_request)))) then
   raise exception 'account_deletion_private_cos_incomplete' using errcode='PT409';
 end if;
 perform atum_private.account_deletion_operator_retire(p_request,p_operator);$g$;
begin
  if cardinality(string_to_array(v_ddl, v_marker)) is distinct from 2 then
    raise exception '0672 account_deletion_erase_principal predecessor drift';
  end if;
  execute replace(v_ddl, v_marker, v_guard);
end $s10_erasure$;

-- ── 11. Grants & Predecessor Ledger Finalization ─────────────────────────────────────────────
do $grants$
declare f record;
begin
  for f in
    select p.oid::regprocedure::text as sig, n.nspname, p.proname
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where p.oid in (
      'atum_private.company_rollout_principal_held(uuid)'::regprocedure,
      'atum_private.company_rollout_company_held(uuid)'::regprocedure,
      'atum_private.company_rollout_is_held(uuid,uuid)'::regprocedure,
      'atum_private.company_rollout_hold_on_workspace()'::regprocedure,
      'atum_private.company_s2_policy_rollout_hold_guard()'::regprocedure,
      'atum_private.company_turns_close_room(uuid,text,text)'::regprocedure,
      'atum_private.company_agent_room_manifest_bump(uuid,uuid)'::regprocedure,
      'atum_private.company_agent_rooms_guard()'::regprocedure,
      'atum_private.company_agent_rooms_after_change()'::regprocedure,
      'atum_private.company_agent_room_seed_default(uuid,uuid)'::regprocedure,
      'atum_private.company_agent_room_on_cutover_serving()'::regprocedure,
      'atum_private.company_multi_room_eligible(uuid,uuid)'::regprocedure,
      'atum_private.company_agent_room_incarnation(uuid,uuid,bigint)'::regprocedure,
      'atum_private.company_agent_room_profile_digest(uuid,uuid,uuid)'::regprocedure,
      'atum.company_agent_room_claim_pending(uuid,uuid,uuid)'::regprocedure,
      'atum.company_agent_room_bind_pending(uuid,uuid,text,jsonb)'::regprocedure,
      'atum.company_agent_room_recover(uuid,uuid,text,text[],jsonb)'::regprocedure,
      'atum.company_agent_room_complete_open(uuid,uuid,text,jsonb)'::regprocedure,
      'atum.company_agent_room_quarantine(uuid,text)'::regprocedure,
      'atum.company_agent_room_bot_left(uuid,jsonb)'::regprocedure,
      'atum_private.company_agent_room_manifest_json(uuid,uuid,bigint)'::regprocedure,
      'atum.company_agent_room_manifest(text)'::regprocedure,
      'atum.host_company_room_manifest(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure,
      'atum_private.company_s2_allowed_rooms(uuid,text,boolean)'::regprocedure,
      'atum_private.company_s2_health_rooms_valid(uuid,text,text,text[],text[])'::regprocedure,
      'atum_private.company_brain_multi_room_guard()'::regprocedure,
      'atum.host_company_brain_turn_retrieval(uuid,uuid,text,uuid,text,jsonb)'::regprocedure,
      'atum_private.company_agent_room_retire_dm(uuid,text)'::regprocedure,
      'atum_private.company_agent_rooms_on_membership_change()'::regprocedure,
      'atum_private.company_agent_rooms_on_workspace_retire()'::regprocedure,
      'atum_private.company_agent_rooms_on_deletion()'::regprocedure,
      'atum_private.account_deletion_agent_room_scheduled_request(uuid,uuid)'::regprocedure,
      'atum.company_agent_room_erasure_claim(text,integer,integer)'::regprocedure,
      'atum.company_agent_room_erasure_complete(uuid,uuid,jsonb)'::regprocedure
    ) or p.oid in (select signature::regprocedure from atum_private.company_agent_rooms_predecessors)
      or p.oid in (select copy_signature::regprocedure from atum_private.company_agent_rooms_predecessors)
  loop
    execute 'revoke all on function ' || f.sig || ' from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress';
    if f.nspname = 'atum' and f.proname not like '%\_pre\_0672'
      and f.proname not in ('host_company_room_manifest','host_company_brain_turn_retrieval') then
      execute 'grant execute on function ' || f.sig || ' to service_role';
    end if;
  end loop;
  grant execute on function atum.company_turn_model_dispatched(uuid,text) to ledger_service;
  if exists (select 1 from pg_roles where rolname = 'atum_host_bridge') then
    execute 'grant execute on function atum.host_company_room_manifest(uuid, uuid, text, uuid, uuid, bigint), atum.host_company_brain_turn_retrieval(uuid, uuid, text, uuid, text, jsonb) to atum_host_bridge';
  end if;
end $grants$;

update atum_private.company_agent_rooms_predecessors p
  set installed_md5 = (select md5(pr.prosrc) from pg_proc pr where pr.oid = p.signature::regprocedure);

do $verify$
begin
  if (select count(*) from atum_private.company_agent_rooms_predecessors) <> 14
    or exists (select 1 from atum_private.company_agent_rooms_predecessors where installed_md5 is null or installed_md5 = body_md5) then
    raise exception '0672 predecessor ledger incomplete (count=%)',
      (select count(*) from atum_private.company_agent_rooms_predecessors);
  end if;
end $verify$;

drop function pg_temp.s1_capture(text, text);

notify pgrst, 'reload schema';
commit;
