-- REQ-TEAMSPACE-SIMPLE-BASE-01 · S2 · Migration 0673
-- Resumable Server Adoption (Fresh Placement + Retained Cutover),
-- Decoupled Funding Initialization, Single-Authority Switch (Zero Dual Execution),
-- Legacy Pair Retirement with Preserved Teardown/Purge/Receipts/Settlement,
-- and App Review Hold Exclusion.
--
-- Standing Rule 1:
--   * Every new table lives in atum_private with RLS enabled and zero direct grants.
--   * Every new/wrapped/replaced function has SECURITY DEFINER, fixed
--     search_path = pg_catalog, pg_temp, schema-qualified names, and explicit REVOKE ALL
--     from PUBLIC/anon/authenticated.
--   * Every renamed predecessor copy (`_pre_0673`) is strictly owner-only.
--   * None of 0655's 14 `company_s2_predecessors`, 0672's 14 `company_agent_rooms_predecessors`,
--     or 0646's `account_deletion_erase_principal` are modified.
--
-- Rollback: supabase/rollbacks/0673_company_s2_adoption.down.sql
begin;
set local lock_timeout = '5s';

-- ── 0. Guards ────────────────────────────────────────────────────────────────────────────────
do $guard$
begin
  if to_regclass('atum_private.company_s2_adoptions') is not null
    or to_regclass('atum_private.company_s2_adoption_predecessors') is not null then
    raise exception '0673 is already applied';
  end if;
  if to_regclass('atum_private.company_agent_rooms') is null
    or to_regclass('atum_private.company_rollout_holds') is null
    or to_regclass('atum_private.company_runtime_cutovers') is null
    or to_regclass('atum_private.company_private_cos_pairs') is null
    or to_regclass('atum_private.company_funding_policy') is null
    or to_regprocedure('atum_private.company_rollout_is_held(uuid,uuid)') is null
    or to_regprocedure('atum_private.company_fresh_empty(uuid,uuid)') is null
    or to_regprocedure('atum_private.agent_ratelimit_verified(uuid)') is null
    or to_regprocedure('atum.company_runtime_fresh_begin(uuid,uuid,bigint)') is null
    or to_regprocedure('atum.company_runtime_fresh_finish(uuid,uuid,bigint,uuid,jsonb)') is null
    or to_regprocedure('atum.company_runtime_cutover_finish(uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_private_cos_work(uuid,text,uuid)') is null then
    raise exception '0673 requires 0395, 0404, 0466, 0532, 0586, 0648, 0655, and 0672';
  end if;
end $guard$;

-- ── 1. Predecessor Ledger (byte-for-byte rollback support) ───────────────────────────────────
create table atum_private.company_s2_adoption_predecessors (
  signature text primary key,
  mode text not null check (mode in ('wrap', 'replace', 'inject')),
  copy_signature text,
  ddl text not null,
  body_md5 text not null check (body_md5 ~ '^[0-9a-f]{32}$'),
  installed_md5 text check (installed_md5 ~ '^[0-9a-f]{32}$'),
  captured_at timestamptz not null default clock_timestamp(),
  check ((mode = 'wrap') = (copy_signature is not null))
);

create function pg_temp.s2a_capture(p_signature text, p_mode text) returns text
language plpgsql as $$
declare
  v_oid oid := to_regprocedure(p_signature);
  v_ddl text; v_md5 text; v_name text := split_part(p_signature, '(', 1);
  v_head text; v_copy text; v_at integer;
begin
  if v_oid is null then raise exception '0673 predecessor missing: %', p_signature; end if;
  select md5(prosrc) into v_md5 from pg_proc where oid = v_oid;
  v_ddl := pg_get_functiondef(v_oid);
  if p_mode = 'wrap' then
    v_head := 'FUNCTION ' || v_name || '(';
    v_at := position(v_head in v_ddl);
    v_copy := v_name || '_pre_0673(' || substr(p_signature, length(v_name) + 2);
    if v_at = 0 or to_regprocedure(v_copy) is not null then
      raise exception '0673 predecessor copy refused: %', p_signature;
    end if;
    execute overlay(v_ddl placing 'FUNCTION ' || v_name || '_pre_0673(' from v_at for length(v_head));
    execute 'revoke all on function ' || v_copy || ' from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress';
    if (select md5(prosrc) from pg_proc where oid = to_regprocedure(v_copy)) is distinct from v_md5 then
      raise exception '0673 predecessor copy differs: %', p_signature;
    end if;
  end if;
  insert into atum_private.company_s2_adoption_predecessors(signature, mode, copy_signature, ddl, body_md5)
    values (p_signature, p_mode, v_copy, v_ddl, v_md5);
  return v_ddl;
end $$;

-- ── 2. Private Tables (RLS on, zero direct grants) ───────────────────────────────────────────
-- Approved bounded defaults for initializing missing new-company funding caps (never creates credit).
create table atum_private.company_s2_funding_defaults (
  singleton boolean primary key default true check (singleton),
  task_limit_micro_protons bigint not null check (task_limit_micro_protons between 1 and 9007199254740991),
  company_daily_limit_micro_protons bigint not null check (company_daily_limit_micro_protons between 1 and 9007199254740991),
  requester_daily_limit_micro_protons bigint not null check (requester_daily_limit_micro_protons between 1 and 9007199254740991),
  compute_seconds integer not null check (compute_seconds between 1 and 86400),
  updated_at timestamptz not null default clock_timestamp(),
  check (task_limit_micro_protons <= requester_daily_limit_micro_protons
    and requester_daily_limit_micro_protons <= company_daily_limit_micro_protons)
);

-- The operator installs approved bounded defaults separately. Absence leaves explicit
-- caps required by 0655. Never infer owner authorization from model pricing.

-- Registered host capacity bounds for S2 placement admission.
create table atum_private.company_s2_host_capacities (
  computer uuid not null,
  incarnation uuid not null,
  max_agents integer not null check (max_agents between 1 and 10000),
  updated_at timestamptz not null default clock_timestamp(),
  primary key (computer, incarnation)
);

-- Cheap per-(company, member, admission_epoch) incarnation metadata for adopted companies,
-- replacing legacy company_private_cos_pairs minting for new joins & rejoins.
create table atum_private.company_agent_room_incarnations (
  company uuid not null,
  member uuid not null,
  admission_epoch bigint not null check (admission_epoch between 1 and 9007199254740991),
  membership_incarnation uuid not null unique default gen_random_uuid(),
  name_override text check (name_override is null or char_length(name_override) between 1 and 128),
  member_notes text not null default '' check (char_length(member_notes) <= 16000),
  profile_revision bigint not null default 1 check (profile_revision between 1 and 9007199254740991),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  primary key (company, member, admission_epoch),
  foreign key (company, member) references atum_private.company_memberships(company, member)
);

-- Drop 0672's legacy FK from company_agent_rooms -> company_private_cos_pairs so adopted
-- companies mint fresh DM incarnations in company_agent_room_incarnations without creating
-- legacy company_private_cos_pairs rows. Restored by 0673.down.sql.
do $drop_legacy_fk$
declare v_con name;
begin
  select c.conname into v_con
  from pg_constraint c
  where c.conrelid = 'atum_private.company_agent_rooms'::regclass
    and c.contype = 'f'
    and c.confrelid = 'atum_private.company_private_cos_pairs'::regclass;
  if v_con is not null then
    execute format('alter table atum_private.company_agent_rooms drop constraint %I', v_con);
  end if;
end $drop_legacy_fk$;

-- Resumable server adoption state machine keyed by (company, agent).
create table atum_private.company_s2_adoptions (
  company uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  executor uuid not null references atum.matrix_executors(id) on delete restrict,
  mode text not null check (mode in ('fresh', 'retained')),
  state text not null default 'planned' check (state in (
    'planned', 'freezing', 'drained', 'switching', 'adopted', 'aborted', 'repair_required'
  )),
  target_computer uuid,
  target_incarnation uuid,
  target_image text check (target_image is null or length(btrim(target_image)) between 1 and 512),
  target_home_root text check (target_home_root is null or length(btrim(target_home_root)) between 1 and 512),
  target_credential_binding text check (target_credential_binding is null or length(btrim(target_credential_binding)) between 1 and 512),
  default_channel uuid,
  default_room text check (default_room is null or (length(default_room) between 4 and 512 and default_room ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$')),
  model_alias text not null check (length(btrim(model_alias)) between 1 and 128),
  funding_initialized boolean not null default false,
  funding_snapshot jsonb not null,
  inventory jsonb not null,
  fence_evidence jsonb,
  switched_at timestamptz,
  aborted_at timestamptz,
  abort_reason text check (abort_reason is null or length(btrim(abort_reason)) between 1 and 200),
  repair_reason text check (repair_reason is null or length(btrim(repair_reason)) between 1 and 200),
  legacy_pairs_total integer not null default 0 check (legacy_pairs_total >= 0),
  legacy_pairs_retired integer not null default 0 check (legacy_pairs_retired >= 0),
  started_by text not null check (length(btrim(started_by)) between 1 and 128),
  history jsonb not null default '[]'::jsonb,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  primary key (company, agent),
  unique (company),
  unique (agent),
  foreign key (company, default_channel) references atum_private.company_channels(company, id),
  check ((state in ('freezing', 'drained', 'switching', 'adopted', 'repair_required')) = (default_channel is not null and default_room is not null)),
  check ((state in ('adopted', 'repair_required')) = (switched_at is not null)),
  check ((state = 'aborted') = (aborted_at is not null and abort_reason is not null)),
  check ((state = 'repair_required') = (repair_reason is not null))
);

-- Durable per-pair retirement receipts written when adoption retires legacy private CoS pairs.
create table atum_private.company_s2_adoption_pair_retirements (
  membership_incarnation uuid primary key references atum_private.company_private_cos_pairs(membership_incarnation) on delete restrict,
  company uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  member uuid not null references atum.principals(id) on delete restrict,
  legacy_agent uuid,
  legacy_executor uuid,
  prior_state text not null check (prior_state in ('uncreated', 'preparing', 'ready')),
  had_executor boolean not null,
  had_session boolean not null,
  financial_closed_at timestamptz not null,
  retired_at timestamptz not null,
  purge_at timestamptz not null,
  teardown_state text not null check (teardown_state in ('not_required', 'pending', 'revoking', 'complete')),
  teardown_at timestamptz,
  receipt jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  foreign key (company, agent) references atum_private.company_s2_adoptions(company, agent) on delete restrict,
  check (purge_at = retired_at + interval '30 days')
);
create index company_s2_adoption_pair_retirements_company
  on atum_private.company_s2_adoption_pair_retirements(company, teardown_state);

do $rls$
declare t text;
begin
  foreach t in array array[
    'company_s2_adoption_predecessors',
    'company_s2_funding_defaults',
    'company_s2_host_capacities',
    'company_agent_room_incarnations',
    'company_s2_adoptions',
    'company_s2_adoption_pair_retirements'
  ] loop
    execute format('alter table atum_private.%I enable row level security', t);
    execute format('revoke all on table atum_private.%I from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress', t);
  end loop;
end $rls$;

-- ── 3. Hold Bridge, Adoption Predicates, Host Capacity & Funding Initialization ──────────────
-- A missing hold authority must never mean permission.
create function atum_private.company_s2_rollout_held(p_company uuid, p_actor uuid default null) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select atum_private.company_rollout_is_held(p_company, p_actor)
$$;

create function atum_private.company_s2_company_adopted(p_company uuid) returns boolean
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
begin
  return p_company is not null
    and exists (
      select 1 from atum_private.company_s2_adoptions a
      where a.company = p_company and a.state in ('adopted', 'repair_required')
    );
end $$;

create function atum_private.company_s2_legacy_frozen(p_company uuid) returns boolean
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
begin
  return p_company is not null
    and exists (
      select 1 from atum_private.company_s2_adoptions a
      where a.company = p_company
        and a.state in ('freezing', 'drained', 'switching', 'adopted', 'repair_required')
    );
end $$;

create function atum_private.company_s2_legacy_member_frozen(p_company uuid, p_member uuid) returns boolean
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
begin
  return p_company is not null
    and not atum_private.company_rollout_principal_held(p_member)
    and exists (
      select 1 from atum_private.company_s2_adoptions a
      where a.company = p_company
        and a.state in ('freezing', 'drained', 'switching', 'adopted', 'repair_required')
    );
end $$;

create function atum_private.company_s2_host_capacity_status(
  p_computer uuid, p_incarnation uuid, p_exclude_agent uuid default null
) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_registered boolean;
  v_max integer;
  v_active integer;
  v_reserved integer;
  v_used integer;
begin
  if p_computer is null or p_incarnation is null then
    return jsonb_build_object(
      'registered', false, 'capacityConfigured', false, 'available', false,
      'maxAgents', null, 'activeAgents', 0, 'availableSlots', 0
    );
  end if;
  select exists (
    select 1 from atum_private.agent_runtime_hosts h
    where h.computer = p_computer and h.incarnation = p_incarnation
  ) into v_registered;

  select c.max_agents into v_max
  from atum_private.company_s2_host_capacities c
  where c.computer = p_computer and c.incarnation = p_incarnation;

  select count(*)::integer into v_active
  from atum_private.agent_runtime r
  where r.computer = p_computer and r.incarnation = p_incarnation
    and r.agent is distinct from p_exclude_agent
    and ((r.runtime = 'hermes' and r.desired <> 'stopped') or r.state = 'moving');

  select count(*)::integer into v_reserved
  from atum_private.company_s2_adoptions a
  where a.target_computer = p_computer and a.target_incarnation = p_incarnation
    and a.agent is distinct from p_exclude_agent
    and a.state in ('freezing', 'drained', 'switching')
    and not exists (
      select 1 from atum_private.agent_runtime r
      where r.agent = a.agent and r.computer = p_computer and r.incarnation = p_incarnation
        and ((r.runtime = 'hermes' and r.desired <> 'stopped') or r.state = 'moving')
    );

  v_used := coalesce(v_active, 0) + coalesce(v_reserved, 0);
  return jsonb_build_object(
    'registered', v_registered,
    'capacityConfigured', v_max is not null,
    'available', v_registered and v_max is not null and v_used < v_max,
    'maxAgents', v_max,
    'activeAgents', v_used,
    'availableSlots', case when v_max is null then 0 else greatest(0, v_max - v_used) end
  );
end $$;

-- Decoupled funding initialization:
--   * Preserves existing caps, disabled funding (`enabled = false`), payer stops, and owner choices.
--   * Initializes missing new-company row or missing NULL daily caps from approved bounded defaults only.
--   * NEVER creates wallet credit and NEVER raises/bypasses explicit caps.
create function atum_private.company_funding_policy_initialize(
  p_company uuid, p_fill_missing_caps boolean default false
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  m atum_private.matrix_model_policy;
  c atum_private.matrix_model_catalog;
  d atum_private.cloud_dispatch_policy;
  fd atum_private.company_s2_funding_defaults;
  pol atum_private.company_funding_policy;
  v_changed boolean := false;
  v_new_comp_daily bigint;
  v_new_req_daily bigint;
  v_payer_stopped boolean;
  v_balance bigint := 0;
begin
  if p_company is null then raise exception 'matrix_invalid'; end if;
  if p_fill_missing_caps and atum_private.company_s2_rollout_held(p_company, null) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;

  select * into m from atum_private.matrix_model_policy where singleton and active;
  select * into c from atum_private.matrix_model_catalog where alias = m.default_alias and active;
  select * into d from atum_private.cloud_dispatch_policy where singleton and active;
  select * into fd from atum_private.company_s2_funding_defaults where singleton;

  select * into pol from atum_private.company_funding_policy where company = p_company for update;
  if p_fill_missing_caps and fd.singleton is null and
    (pol.company is null or pol.company_daily_limit_micro_protons is null
      or pol.requester_daily_limit_micro_protons is null) then
    raise exception 'company_adoption_blocked' using errcode='55000', detail='funding_defaults_unapproved';
  end if;
  if pol.company is null then
    if m.singleton is null or c.alias is null then
      return jsonb_build_object('initialized', false, 'changed', false, 'reason', 'model_policy_unavailable');
    end if;
    insert into atum_private.company_funding_policy(
      company, enabled, task_limit, revision, model_policy_digest, compute_seconds,
      company_daily_limit_micro_protons, requester_daily_limit_micro_protons
    ) values (
      p_company,
      true,
      case when p_fill_missing_caps then fd.task_limit_micro_protons else coalesce(d.model_ceiling_micro_protons, c.max_turn_micro_protons) end,
      1,
      m.policy_digest,
      case when p_fill_missing_caps then fd.compute_seconds else coalesce(d.compute_seconds, 120) end,
      case when p_fill_missing_caps then fd.company_daily_limit_micro_protons else null end,
      case when p_fill_missing_caps then fd.requester_daily_limit_micro_protons else null end
    )
    on conflict (company) do nothing;
    select * into pol from atum_private.company_funding_policy where company = p_company for update;
    v_changed := pol.company is not null;
  elsif p_fill_missing_caps and fd.singleton then
    -- Preserve enabled (including disabled funding), preserve explicit task_limit,
    -- preserve non-null daily caps; fill ONLY missing NULL daily caps from bounded defaults.
    v_new_comp_daily := coalesce(pol.company_daily_limit_micro_protons, fd.company_daily_limit_micro_protons);
    v_new_req_daily := coalesce(
      pol.requester_daily_limit_micro_protons,
      least(fd.requester_daily_limit_micro_protons, v_new_comp_daily)
    );
    if v_new_comp_daily is distinct from pol.company_daily_limit_micro_protons
      or v_new_req_daily is distinct from pol.requester_daily_limit_micro_protons
    then
      update atum_private.company_funding_policy
        set company_daily_limit_micro_protons = v_new_comp_daily,
            requester_daily_limit_micro_protons = v_new_req_daily,
            revision = revision + 1
        where company = p_company
        returning * into pol;
      v_changed := true;
    end if;
  end if;

  select exists (select 1 from atum_private.hermes_payer_stops ps where ps.payer = p_company)
    into v_payer_stopped;
  -- Workspace creation can precede ledger initialization. Only explicit funding
  -- requests project a balance, and a failed read must fail the request.
  if p_fill_missing_caps then
    select (ledger._balances(p_company)->>'available')::bigint into v_balance;
  end if;

  return jsonb_build_object(
    'schemaVersion', 1,
    'companyId', p_company,
    'initialized', pol.company is not null,
    'changed', v_changed,
    'enabled', coalesce(pol.enabled, false),
    'payerStopped', v_payer_stopped,
    'taskLimit', pol.task_limit,
    'companyDailyLimitMicroProtons', pol.company_daily_limit_micro_protons,
    'requesterDailyLimitMicroProtons', pol.requester_daily_limit_micro_protons,
    'revision', coalesce(pol.revision, 0),
    'walletBalanceMicroProtons', v_balance
  );
end $$;

-- Decouple baseline funding policy creation from company_private_cos_pairs insert:
-- initialize baseline policy on workspace insert for non-held companies (preserves explicit
-- cap requirement for S2 policy guard and never touches held companies).
create function atum_private.company_funding_policy_on_workspace_create() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if not atum_private.company_s2_rollout_held(new.principal, new.created_by)
    and not atum_private.company_s2_rollout_held(new.principal, new.owner)
  then
    perform atum_private.company_funding_policy_initialize(new.principal, false);
  end if;
  return null;
end $$;

create trigger b_company_funding_policy_on_workspace_create
  after insert on atum_private.company_workspaces
  for each row execute function atum_private.company_funding_policy_on_workspace_create();

-- Leave the 0395 fallback trigger intact, including its exact held-tenant behavior.

-- ── 4. Membership Sync, Incarnations, Profile & Receipt Preservation ─────────────────────────
-- Helper: retire a single legacy company_private_cos_pairs row cleanly via financial close,
-- session/executor revocation, teardown queueing, and durable receipt (when adoption exists).
create function atum_private.company_s2_retire_one_pair(
  p_incarnation uuid, p_adoption_agent uuid default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  p atum_private.company_private_cos_pairs;
  j atum_private.company_private_cos_identity_jobs;
  x atum.matrix_executors;
  v_now timestamptz := statement_timestamp();
  v_prior_state text;
  v_had_executor boolean := false;
  v_had_session boolean := false;
  v_teardown_state text := 'not_required';
  v_teardown_at timestamptz := null;
  v_receipt jsonb;
begin
  select * into p from atum_private.company_private_cos_pairs
    where membership_incarnation = p_incarnation for update;
  if not found then return null; end if;

  if p.state in ('retired', 'purged') then
    return jsonb_build_object(
      'membershipIncarnation', p.membership_incarnation,
      'memberPrincipal', p.member,
      'state', p.state,
      'alreadyRetired', true
    );
  end if;

  v_prior_state := p.state;
  perform atum_private.company_private_cos_retire_financial(p.membership_incarnation);

  update atum_private.company_private_cos_pairs
    set state = 'retired',
        greeting_state = 'retired',
        retired_at = v_now,
        purge_at = v_now + interval '30 days',
        authority_epoch = authority_epoch + 1,
        context_epoch = context_epoch + 1,
        updated_at = clock_timestamp()
    where membership_incarnation = p.membership_incarnation
    returning * into p;

  update atum_private.company_private_cos_greetings
    set state = 'retired'
    where membership_incarnation = p.membership_incarnation
      and state in ('pending', 'publishing');

  select * into j from atum_private.company_private_cos_identity_jobs
    where membership_incarnation = p.membership_incarnation for update;
  if found then
    select * into x from atum.matrix_executors where id = j.executor for update;
    v_had_executor := x.id is not null;
    v_had_session := v_had_executor and x.session_id is not null;
    if v_had_executor then
      v_teardown_state := 'pending';
      update atum_private.cloud_enrollments
        set state = 'revoking', trust = 'recovery_needed', updated_at = clock_timestamp()
        where executor = j.executor and state not in ('revoking', 'revoked');
      update atum.matrix_executors
        set state = 'revoking', expires_at = null, updated_at = clock_timestamp()
        where id = j.executor and state not in ('revoking', 'revoked');
    else
      v_teardown_state := 'complete';
      v_teardown_at := clock_timestamp();
    end if;
    update atum_private.company_private_cos_identity_jobs
      set state = 'retired',
          teardown_state = v_teardown_state,
          teardown_at = coalesce(v_teardown_at, teardown_at)
      where membership_incarnation = p.membership_incarnation
      returning * into j;
  end if;

  v_receipt := jsonb_build_object(
    'schemaVersion', 1,
    'membershipIncarnation', p.membership_incarnation,
    'companyId', p.company,
    'memberPrincipal', p.member,
    'priorState', v_prior_state,
    'legacyAgentPrincipal', j.agent,
    'legacyExecutorId', j.executor,
    'hadExecutor', v_had_executor,
    'hadSession', v_had_session,
    'financialClosedAt', clock_timestamp(),
    'retiredAt', p.retired_at,
    'purgeAt', p.purge_at,
    'teardownState', v_teardown_state,
    'teardownAt', v_teardown_at
  );

  if p_adoption_agent is not null then
    insert into atum_private.company_s2_adoption_pair_retirements(
      membership_incarnation, company, agent, member, legacy_agent, legacy_executor,
      prior_state, had_executor, had_session, financial_closed_at, retired_at, purge_at,
      teardown_state, teardown_at, receipt
    ) values (
      p.membership_incarnation, p.company, p_adoption_agent, p.member, j.agent, j.executor,
      v_prior_state, v_had_executor, v_had_session, clock_timestamp(), p.retired_at, p.purge_at,
      v_teardown_state, v_teardown_at, v_receipt
    )
    on conflict (membership_incarnation) do nothing;
  end if;

  return v_receipt;
end $$;

-- Stop M0395:306-345 membership trigger from minting new legacy cos_pairs for adopted
-- companies (excluding held actors), while preserving teardown, purge, financial close,
-- and full predecessor behavior for non-adopted companies and held scopes.
select pg_temp.s2a_capture('atum_private.company_private_cos_membership_sync()', 'replace');
create or replace function atum_private.company_private_cos_membership_sync() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  p atum_private.company_private_cos_pairs;
  v_adoption_agent uuid;
begin
  perform 1 from atum_private.company_workspaces where principal=new.company for share;
  select * into p from atum_private.company_private_cos_pairs
    where company = new.company and member = new.member
      and state in ('uncreated', 'preparing', 'ready')
    for update;

  -- Adopted company + non-held actor: NEVER mint new legacy cos_pairs or legacy greetings.
  -- Mint cheap S1/S2 incarnation metadata only, and retire any leftover legacy pair cleanly.
  if atum_private.company_s2_company_adopted(new.company)
    and not atum_private.company_rollout_principal_held(new.member)
  then
    if atum_private.company_s2_rollout_held(new.company, new.member) then return new; end if;
    select a.agent into v_adoption_agent from atum_private.company_s2_adoptions a where a.company = new.company;
    if new.state = 'active' and new.admission_epoch > 0 then
      if p.membership_incarnation is not null then
        perform atum_private.company_s2_retire_one_pair(p.membership_incarnation, v_adoption_agent);
      end if;
      insert into atum_private.company_agent_room_incarnations(company, member, admission_epoch)
      values (new.company, new.member, new.admission_epoch)
      on conflict (company, member, admission_epoch) do nothing;
    elsif p.membership_incarnation is not null and new.state <> 'active' then
      perform atum_private.company_s2_retire_one_pair(p.membership_incarnation, v_adoption_agent);
    end if;
    return new;
  end if;

  -- Non-adopted company OR held company OR held actor (e.g., c1c00002): exact 0395 behavior.
  if new.state = 'active' and new.admission_epoch > 0 then
    if p.membership_incarnation is null or p.membership_epoch <> new.admission_epoch then
      if p.membership_incarnation is not null then
        perform atum_private.company_private_cos_retire_financial(p.membership_incarnation);
        update atum_private.company_private_cos_pairs set state = 'retired', greeting_state = 'retired',
          retired_at = statement_timestamp(), purge_at = statement_timestamp() + interval '30 days',
          authority_epoch = authority_epoch + 1, context_epoch = context_epoch + 1, updated_at = clock_timestamp()
          where membership_incarnation = p.membership_incarnation;
        update atum_private.company_private_cos_identity_jobs set state = 'retired', teardown_state = 'pending'
          where membership_incarnation = p.membership_incarnation;
      end if;
      insert into atum_private.company_private_cos_pairs(company, member, membership_incarnation, membership_epoch)
        values (new.company, new.member, gen_random_uuid(), new.admission_epoch) returning * into p;
      insert into atum_private.company_private_cos_greetings(company, member, membership_incarnation)
        values (new.company, new.member, p.membership_incarnation);
    end if;
  elsif p.membership_incarnation is not null and new.state <> 'active' then
    perform atum_private.company_private_cos_retire_financial(p.membership_incarnation);
    update atum_private.company_private_cos_pairs set state = 'retired', greeting_state = 'retired',
      retired_at = statement_timestamp(), purge_at = statement_timestamp() + interval '30 days',
      authority_epoch = authority_epoch + 1, context_epoch = context_epoch + 1, updated_at = clock_timestamp()
      where membership_incarnation = p.membership_incarnation;
    update atum_private.company_private_cos_identity_jobs set state = 'retired', teardown_state = 'pending'
      where membership_incarnation = p.membership_incarnation;
    update atum_private.cloud_enrollments set state = 'revoking', trust = 'recovery_needed', updated_at = clock_timestamp()
      where executor = (select executor from atum_private.company_private_cos_identity_jobs
        where membership_incarnation = p.membership_incarnation) and state not in ('revoking', 'revoked');
    update atum.matrix_executors set state = 'revoking', expires_at = null
      where id = (select executor from atum_private.company_private_cos_identity_jobs
        where membership_incarnation = p.membership_incarnation) and state not in ('revoking', 'revoked');
  end if;
  return new;
end $$;

-- Follow the S1 erasure receipt for a real DM. Profile-only metadata has
-- no room worker, so clear it on loss of access, including account deletion.
create function atum_private.company_s2_adoption_profile_cleanup() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_company uuid; v_member uuid; v_epoch bigint; v_incarnation uuid;
begin
  case tg_table_name
    when 'company_agent_room_erasures' then v_incarnation := new.membership_incarnation;
    when 'company_workspaces' then v_company := new.principal;
    when 'principals' then v_member := new.id;
    when 'company_memberships' then
      v_company := old.company; v_member := old.member; v_epoch := old.admission_epoch;
    else raise exception 'matrix_invalid';
  end case;
  with cleared as (
    update atum_private.company_agent_room_incarnations i set name_override=null,member_notes=''
    where (v_incarnation is not null and i.membership_incarnation=v_incarnation)
      or (v_incarnation is null and (v_company is null or i.company=v_company)
        and (v_member is null or i.member=v_member) and (v_epoch is null or i.admission_epoch=v_epoch)
        and not exists (select from atum_private.company_agent_rooms r
          where r.membership_incarnation=i.membership_incarnation and r.purged_at is null))
    returning i.membership_incarnation,i.member
  )
  delete from atum_private.company_cos_profile_requests q using cleared i
    where q.incarnation=i.membership_incarnation and q.actor=i.member;
  return null;
end $$;
create trigger company_s2_profile_on_erasure after update of state on atum_private.company_agent_room_erasures
  for each row when (new.state='verified_complete' and old.state<>new.state)
  execute function atum_private.company_s2_adoption_profile_cleanup();
create trigger company_s2_profile_on_workspace after update of retired_at on atum_private.company_workspaces
  for each row when (old.retired_at is null and new.retired_at is not null)
  execute function atum_private.company_s2_adoption_profile_cleanup();
create trigger company_s2_profile_on_deletion after update of state on atum.principals
  for each row when (new.kind='human' and new.state='deleting' and old.state<>new.state)
  execute function atum_private.company_s2_adoption_profile_cleanup();
create trigger company_s2_profile_on_departure after update of state,admission_epoch on atum_private.company_memberships
  for each row when (old.state='active' and (new.state<>'active' or new.admission_epoch<>old.admission_epoch))
  execute function atum_private.company_s2_adoption_profile_cleanup();

-- Resolve DM incarnation from company_agent_room_incarnations first (for adopted companies
-- with no live legacy pair), falling back to live company_private_cos_pairs (for S1-only).
select pg_temp.s2a_capture('atum_private.company_agent_room_incarnation(uuid,uuid,bigint)', 'replace');
create or replace function atum_private.company_agent_room_incarnation(
  p_company uuid, p_member uuid, p_admission_epoch bigint
) returns uuid
language plpgsql stable strict security definer set search_path = pg_catalog, pg_temp as $$
declare incarnation uuid;
begin
  select i.membership_incarnation into incarnation
  from atum_private.company_agent_room_incarnations i
  where i.company = p_company and i.member = p_member and i.admission_epoch = p_admission_epoch;
  if found then return incarnation; end if;

  select p.membership_incarnation into incarnation
  from atum_private.company_private_cos_pairs p
  where p.company = p_company and p.member = p_member and p.membership_epoch = p_admission_epoch
    and p.state in ('uncreated', 'preparing', 'ready');
  if not found then raise exception 'matrix_denied'; end if;
  return incarnation;
end $$;

-- Preserve frozen GET/POST private-cos profile wire shapes for adopted companies whose legacy
-- pairs have been retired (using company_agent_room_incarnations + shared bot profile).
select pg_temp.s2a_capture('atum.company_private_cos_profile_read(uuid,uuid)', 'wrap');
create or replace function atum.company_private_cos_profile_read(p_actor uuid, p_company uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  cm atum_private.company_memberships;
  inc atum_private.company_agent_room_incarnations;
  a atum_private.company_ai_agents;
  bp atum_private.company_bot_profiles;
begin
  if not atum_private.company_s2_company_adopted(p_company)
    or atum_private.company_s2_rollout_held(p_company, p_actor)
  then
    return atum.company_private_cos_profile_read_pre_0673(p_actor, p_company);
  end if;
  perform atum_private.company_role_v13(p_actor, p_company);
  select * into cm from atum_private.company_memberships
    where company = p_company and member = p_actor and state = 'active' and admission_epoch > 0;
  if not found then raise exception 'matrix_denied'; end if;
  select * into inc from atum_private.company_agent_room_incarnations
    where company = p_company and member = p_actor and admission_epoch = cm.admission_epoch;
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum_private.company_ai_agents where company = p_company;
  select * into bp from atum_private.company_bot_profiles where company = p_company;
  return jsonb_build_object(
    'schemaVersion', 1,
    'pair', jsonb_build_object(
      'companyPrincipal', inc.company,
      'memberPrincipal', inc.member,
      'membershipIncarnation', inc.membership_incarnation
    ),
    'displayName', atum_private.company_cos_name(p_company),
    'role', 'chief_of_staff',
    'handle', (atum.alias_of(a.agent)->>'handle'),
    'profileRevision', inc.profile_revision,
    'nameInherited', inc.name_override is null,
    'avatarMxc', case when bp.company is not null then bp.avatar_mxc else a.avatar_mxc end,
    'notes', coalesce(a.notes, ''),
    'memberNotes', inc.member_notes
  );
end $$;

select pg_temp.s2a_capture('atum.company_private_cos_profile_write(uuid,uuid,jsonb)', 'wrap');
create or replace function atum.company_private_cos_profile_write(p_actor uuid, p_company uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  prior atum_private.company_cos_profile_requests;
  cm atum_private.company_memberships;
  inc atum_private.company_agent_room_incarnations;
  v_result jsonb;
  v_request uuid;
  v_incarnation uuid;
  v_name text;
begin
  if not atum_private.company_s2_company_adopted(p_company)
    or atum_private.company_s2_rollout_held(p_company, p_actor)
  then
    return atum.company_private_cos_profile_write_pre_0673(p_actor, p_company, p_input);
  end if;
  if p_input is null or jsonb_typeof(p_input) <> 'object'
    or not p_input ?& array['schemaVersion', 'requestId', 'expectedRevision', 'membershipIncarnation']
    or exists (select 1 from jsonb_object_keys(p_input) k
      where k not in ('schemaVersion', 'requestId', 'expectedRevision', 'membershipIncarnation', 'nameOverride', 'memberNotes'))
    or p_input->'schemaVersion' <> '1'::jsonb
    or not atum_private.json_uuid(p_input->'requestId')
    or atum_private.json_int(p_input->'expectedRevision', 1, 9007199254740990) is null
    or not p_input ?| array['nameOverride', 'memberNotes']
    or not atum_private.json_uuid(p_input->'membershipIncarnation')
  then
    raise exception 'matrix_invalid';
  end if;
  perform 1 from atum_private.company_workspaces where principal=p_company for share;
  perform 1 from atum.principals where id=p_actor for share;
  perform atum_private.company_role_v13(p_actor, p_company);
  v_incarnation := (p_input->>'membershipIncarnation')::uuid;
  select * into cm from atum_private.company_memberships
    where company = p_company and member = p_actor and state = 'active' and admission_epoch > 0 for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into inc from atum_private.company_agent_room_incarnations
    where company = p_company and member = p_actor
      and admission_epoch = cm.admission_epoch
      and membership_incarnation = v_incarnation
    for update;
  if not found then raise exception 'matrix_denied'; end if;
  v_request := (p_input->>'requestId')::uuid;
  perform pg_advisory_xact_lock(hashtextextended('cos-profile:' || p_actor::text || ':' || v_request::text, 432));
  select * into prior from atum_private.company_cos_profile_requests where actor = p_actor and request = v_request;
  if found then
    if prior.company <> p_company or prior.kind <> 'private' or prior.input <> p_input then
      raise exception 'matrix_request_conflict' using errcode = 'PT409';
    end if;
    return prior.result;
  end if;
  if inc.profile_revision <> (p_input->>'expectedRevision')::bigint then
    raise exception 'matrix_request_conflict' using errcode = 'PT409';
  end if;
  if p_input ? 'nameOverride' then
    if p_input->'nameOverride' <> 'null'::jsonb and jsonb_typeof(p_input->'nameOverride') <> 'string' then
      raise exception 'matrix_invalid';
    end if;
    if p_input->'nameOverride' <> 'null'::jsonb then
      v_name := atum_private.company_cos_name_accept(p_input->>'nameOverride');
    end if;
  end if;
  if p_input ? 'memberNotes' and (jsonb_typeof(p_input->'memberNotes') <> 'string' or char_length(p_input->>'memberNotes') > 16000) then
    raise exception 'matrix_invalid';
  end if;
  update atum_private.company_agent_room_incarnations
    set name_override = case when p_input ? 'nameOverride' then v_name else name_override end,
        member_notes = case when p_input ? 'memberNotes' then p_input->>'memberNotes' else member_notes end,
        profile_revision = profile_revision + 1,
        updated_at = clock_timestamp()
    where company = p_company and member = p_actor and admission_epoch = cm.admission_epoch;
  v_result := atum.company_private_cos_profile_read(p_actor, p_company);
  insert into atum_private.company_cos_profile_requests
    values (p_actor, v_request, p_company, 'private', v_incarnation, p_input, v_result);
  return v_result;
end $$;

-- Preserve historical run receipt reads for active members after adoption retired their legacy pair.
select pg_temp.s2a_capture('atum.company_private_cos_receipt(uuid,uuid,uuid)', 'wrap');
create or replace function atum.company_private_cos_receipt(p_actor uuid, p_company uuid, p_run uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.company_ai_runs;
  p atum_private.company_private_cos_pairs;
begin
  select * into r from atum_private.company_ai_runs
    where task = p_run and company = p_company and requester = p_actor and scope_kind = 'company_private_cos';
  if not found then raise exception 'matrix_not_found'; end if;
  select * into p from atum_private.company_private_cos_pairs
    where company = p_company and member = p_actor and membership_incarnation = r.membership_incarnation;
  if found and p.state = 'retired'
    and exists (
      select 1 from atum_private.company_s2_adoption_pair_retirements ar
      where ar.membership_incarnation = p.membership_incarnation and ar.company = p_company and ar.member = p_actor
    )
    and exists (
      select 1 from atum_private.company_memberships cm
      where cm.company = p_company and cm.member = p_actor and cm.state = 'active'
        and cm.admission_epoch = p.membership_epoch
    )
  then
    perform atum_private.company_role_v13(p_actor,p_company);
    return atum_private.company_private_cos_receipt_json(r);
  end if;
  return atum.company_private_cos_receipt_pre_0673(p_actor, p_company, p_run);
end $$;

-- Inject freeze filter into company_private_cos_work: stop auto-claiming desired legacy jobs
-- and stop scheduling new provisioning/greeting on frozen/adopted companies, while keeping
-- unsettled run drain, teardown, and purge (including M0404/M0586) 100% intact.
do $work_freeze$
declare
  v_ddl text := pg_temp.s2a_capture('atum.company_private_cos_work(uuid,text,uuid)', 'inject');
  v_m1 text := 'where x.state=''desired'' and (p_cursor is null or x.membership_incarnation>p_cursor)';
  v_r1 text := v_m1 || ' and not atum_private.company_s2_legacy_member_frozen(x.company,x.member)';
  v_m2 text := 'and pair.state in (''preparing'',''ready'') and (p_cursor is null or j.membership_incarnation>p_cursor)';
  v_r2 text := v_m2 || ' and not atum_private.company_s2_legacy_member_frozen(j.company,j.member)';
begin
  if cardinality(string_to_array(v_ddl, v_m1)) is distinct from 2
    or cardinality(string_to_array(v_ddl, v_m2)) is distinct from 2 then
    raise exception '0673 company_private_cos_work predecessor drift';
  end if;
  execute replace(replace(v_ddl, v_m1, v_r1), v_m2, v_r2);
end $work_freeze$;

-- 0533's check and duplicate-reserve paths return before any receipt insert.
-- Fence the old RPC too, retaining settlement and unrelated specialist agents.
do $pilot$
declare
  ddl text := pg_temp.s2a_capture('atum.s2_company_turn(text,text,text,jsonb,text)', 'inject');
  marker text := 'agent_id:=(b->>''agent'')::uuid;';
begin
  if cardinality(string_to_array(ddl,marker))<>2 then raise exception '0673 pilot predecessor drift'; end if;
  execute replace(ddl, marker, marker || $guard$
  if p_phase <> 'settle' then
    perform 1 from atum_private.company_workspaces where principal=payer_id for share;
    if exists (select from atum_private.company_s2_adoptions a where a.company=payer_id
      and a.agent=agent_id and a.state in ('freezing','drained','switching','adopted','repair_required'))
    then raise exception 'company_adoption_legacy_frozen' using errcode='PT409'; end if;
  end if;
$guard$);
end $pilot$;

-- Block legacy work at issuance, including previously cached claims. Continue
-- to admit stop, settlement, session resolution, teardown and erasure.
do $guard_issuance$
declare sig text; ddl text; predicate text;
begin
  foreach sig in array array[
    'atum.company_private_cos_identity_plan(uuid,text,uuid,jsonb)',
    'atum.company_private_cos_identity_recover(uuid,text,uuid,jsonb)',
    'atum.company_private_cos_room_plan(uuid,text,uuid,jsonb)',
    'atum.company_private_cos_session_mode(uuid,text,uuid)',
    'atum.company_private_cos_session_rotate_begin(uuid,text,uuid,jsonb)',
    'atum.company_private_cos_lifecycle(uuid,text,uuid,text,jsonb)',
    'atum.company_private_cos_controller(uuid,text,uuid,text,jsonb)'
  ] loop
    ddl := pg_temp.s2a_capture(sig, 'inject');
    predicate := case split_part(sig,'(',1)
      when 'atum.company_private_cos_controller' then
        $p$p_resource in ('ready','authority','dispatched','commit','outbox','greeting')$p$
      when 'atum.company_private_cos_lifecycle' then $p$p_resource in ('session_begin','custody')$p$
      else 'true' end;
    if position(E'
begin
' in ddl)=0 then raise exception '0673 guard predecessor drift: %', sig; end if;
    execute regexp_replace(ddl, E'
begin
', E'
begin
' || '  if ' || predicate || $guard$ then
    perform 1 from atum_private.company_workspaces s2_guard_w join atum_private.company_private_cos_identity_jobs s2_guard_j
      on s2_guard_j.company=s2_guard_w.principal where s2_guard_j.executor=p_executor and s2_guard_j.controller=p_controller for share of s2_guard_w;
    if exists (select from atum_private.company_private_cos_identity_jobs s2_guard_j
      where s2_guard_j.executor=p_executor and s2_guard_j.controller=p_controller
        and atum_private.company_s2_legacy_member_frozen(s2_guard_j.company,s2_guard_j.member))
    then raise exception 'company_adoption_legacy_frozen' using errcode='PT409'; end if;
  end if;
$guard$);
  end loop;
end $guard_issuance$;

select pg_temp.s2a_capture('atum_private.company_onboarding_welcome_ready(uuid)', 'wrap');
create or replace function atum_private.company_onboarding_welcome_ready(p_company uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select not atum_private.company_s2_legacy_frozen(p_company)
    and atum_private.company_onboarding_welcome_ready_pre_0673(p_company)
$$;

-- ── 5. Legacy Freeze & App Review Hold Boundary Triggers ─────────────────────────────────────
create function atum_private.company_s2_adoption_hold_guard() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  new.updated_at := clock_timestamp();
  if atum_private.company_s2_rollout_held(new.company, null) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;
  return new;
end $$;

create trigger a0_company_s2_adoption_hold_guard
  before insert or update on atum_private.company_s2_adoptions
  for each row execute function atum_private.company_s2_adoption_hold_guard();

create function atum_private.company_s2_adoption_freeze_guard() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_company uuid;
  v_member uuid;
  v_scope text;
begin
  -- Align each writer with the workspace lock taken by freeze and switch.
  -- Re-read the adoption in a separate statement after waiting for the lock.
  if tg_table_name='s2_company_turn_receipts' then
    perform 1 from atum_private.company_workspaces where principal=new.payer for share;
    if exists (select from atum_private.company_s2_adoptions a where a.company=new.payer
        and a.agent=new.agent and a.state in ('freezing','drained','switching','adopted','repair_required'))
    then raise exception 'company_adoption_legacy_frozen' using errcode='PT409'; end if;
    return new;
  elsif tg_table_name='company_ai_leases' then
    select owner into v_company from atum.matrix_executors where id=new.executor;
  elsif tg_table_name='company_ai_outbox_commits' then
    select company into v_company from atum_private.company_ai_runs where task=new.task;
  else
    v_company := new.company;
  end if;
  perform 1 from atum_private.company_workspaces where principal=v_company for share;
  case tg_table_name
    when 'company_turns' then
      if exists (select from atum_private.company_s2_adoptions a where a.company=new.company
        and a.state in ('freezing','drained','switching','adopted','repair_required')
        and not (a.state='adopted' and new.agent=a.agent
          and not atum_private.company_s2_rollout_held(new.company,new.member))
        and not (new.audience='member' and new.agent<>a.agent and atum_private.company_rollout_principal_held(new.member)))
      then raise exception 'company_adoption_legacy_frozen' using errcode='PT409'; end if;

    when 'company_private_cos_identity_jobs' then
      if tg_op = 'INSERT' then
        if atum_private.company_s2_legacy_member_frozen(new.company, new.member) then
          raise exception 'company_adoption_legacy_frozen' using errcode = 'PT409', detail = 'legacy_pair_provisioning_frozen';
        end if;
      elsif tg_op = 'UPDATE' then
        if new.state in ('provisioned', 'bound') and old.state is distinct from new.state
          and atum_private.company_s2_legacy_member_frozen(new.company, new.member) then
          raise exception 'company_adoption_legacy_frozen' using errcode = 'PT409', detail = 'legacy_pair_provisioning_frozen';
        end if;
      end if;

    when 'company_private_cos_bindings' then
      if atum_private.company_s2_legacy_member_frozen(new.company, new.member) then
        raise exception 'company_adoption_legacy_frozen' using errcode = '55000', detail = 'legacy_pair_binding_frozen';
      end if;

    when 'company_private_cos_pairs' then
      if tg_op = 'UPDATE' and new.state in ('preparing', 'ready') and old.state is distinct from new.state
        and atum_private.company_s2_legacy_member_frozen(new.company, new.member) then
        raise exception 'company_adoption_legacy_frozen' using errcode = '55000', detail = 'legacy_pair_activation_frozen';
      end if;

    when 'company_ai_runs' then
      if new.scope_kind = 'company_channel' then
        if atum_private.company_s2_legacy_frozen(new.company) then
          raise exception 'company_adoption_legacy_frozen' using errcode = '55000', detail = 'legacy_channel_intake_frozen';
        end if;
      elsif new.scope_kind = 'company_private_cos' then
        if atum_private.company_s2_legacy_member_frozen(new.company, new.requester) then
          raise exception 'company_adoption_legacy_frozen' using errcode = '55000', detail = 'legacy_pair_intake_frozen';
        end if;
      end if;

    when 'company_ai_leases' then
      select a.company into v_company from atum_private.company_ai_agents a where a.executor = new.executor;
      if found then
        if atum_private.company_s2_legacy_frozen(v_company) then
          raise exception 'company_adoption_legacy_frozen' using errcode = '55000', detail = 'legacy_company_lease_frozen';
        end if;
      else
        select j.company, j.member into v_company, v_member
          from atum_private.company_private_cos_identity_jobs j where j.executor = new.executor;
        if found and atum_private.company_s2_legacy_member_frozen(v_company, v_member) then
          raise exception 'company_adoption_legacy_frozen' using errcode = '55000', detail = 'legacy_pair_lease_frozen';
        end if;
      end if;

    when 'company_private_cos_greetings' then
      if new.state in ('publishing', 'published') and old.state is distinct from new.state
        and atum_private.company_s2_legacy_member_frozen(new.company, new.member) then
        raise exception 'company_adoption_legacy_frozen' using errcode = '55000', detail = 'legacy_pair_greeting_frozen';
      end if;

    when 'company_onboarding_welcomes' then
      if new.state = 'published' and old.state is distinct from 'published'
        and atum_private.company_s2_legacy_frozen(new.company) then
        raise exception 'company_adoption_legacy_frozen' using errcode = '55000', detail = 'legacy_welcome_frozen';
      end if;

    when 'company_ai_outbox_commits' then
      select r.company, r.requester, r.scope_kind into v_company, v_member, v_scope
        from atum_private.company_ai_runs r where r.task = new.task;
      if found then
        if v_scope = 'company_channel' and atum_private.company_s2_legacy_frozen(v_company) then
          raise exception 'company_adoption_legacy_frozen' using errcode = '55000', detail = 'legacy_channel_outbox_frozen';
        elsif v_scope = 'company_private_cos' and atum_private.company_s2_legacy_member_frozen(v_company, v_member) then
          raise exception 'company_adoption_legacy_frozen' using errcode = '55000', detail = 'legacy_pair_outbox_frozen';
        end if;
      end if;

    else null;
  end case;
  return new;
end $$;

create trigger a0_company_s2_adoption_freeze_pilot
  before insert on atum_private.s2_company_turn_receipts
  for each row execute function atum_private.company_s2_adoption_freeze_guard();
create trigger a0_company_s2_adoption_freeze_turns
  before insert on atum_private.company_turns
  for each row execute function atum_private.company_s2_adoption_freeze_guard();
create trigger a0_company_s2_adoption_freeze_pair_jobs
  before insert or update on atum_private.company_private_cos_identity_jobs
  for each row execute function atum_private.company_s2_adoption_freeze_guard();
create trigger a0_company_s2_adoption_freeze_pair_bindings
  before insert on atum_private.company_private_cos_bindings
  for each row execute function atum_private.company_s2_adoption_freeze_guard();
create trigger a0_company_s2_adoption_freeze_pairs
  before update on atum_private.company_private_cos_pairs
  for each row execute function atum_private.company_s2_adoption_freeze_guard();
create trigger a0_company_s2_adoption_freeze_runs
  before insert on atum_private.company_ai_runs
  for each row execute function atum_private.company_s2_adoption_freeze_guard();
create trigger a0_company_s2_adoption_freeze_leases
  before insert or update on atum_private.company_ai_leases
  for each row execute function atum_private.company_s2_adoption_freeze_guard();
create trigger a0_company_s2_adoption_freeze_greetings
  before update on atum_private.company_private_cos_greetings
  for each row execute function atum_private.company_s2_adoption_freeze_guard();
create trigger a0_company_s2_adoption_freeze_welcomes
  before update on atum_private.company_onboarding_welcomes
  for each row execute function atum_private.company_s2_adoption_freeze_guard();
create trigger a0_company_s2_adoption_freeze_outbox
  before insert on atum_private.company_ai_outbox_commits
  for each row execute function atum_private.company_s2_adoption_freeze_guard();

-- ── 6. Resumable Server Adoption Engine ──────────────────────────────────────────────────────
-- Detect real fresh vs retained placement mode (never lets caller fabricate fresh when history exists).
create function atum_private.company_s2_adoption_detect_mode(p_company uuid, p_agent uuid) returns text
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_fresh boolean := false;
begin
  if atum_private.company_s2_cutover_serving(p_agent) then return 'retained'; end if;
  begin
    perform atum_private.company_fresh_empty(p_company, p_agent);
    v_fresh := true;
  exception when raise_exception then
    v_fresh := false;
  end;

  -- A real predecessor Matrix session requires the retained MAS readback
  -- even if no conversation or home history has been committed yet.
  if v_fresh and exists (select from atum.matrix_executors x
      where x.owner=p_company and x.agent=p_agent and x.session_id is not null) then
    v_fresh := false;
  end if;
  if v_fresh and exists (
    select 1 from atum_private.company_private_cos_bindings pb
    where pb.company = p_company
      and not atum_private.company_s2_rollout_held(p_company, pb.member)
  ) then
    v_fresh := false;
  end if;
  if v_fresh and exists (
    select 1 from atum_private.company_ai_runs r
    where r.company = p_company
      and (r.scope_kind = 'company_channel'
        or not atum_private.company_s2_rollout_held(p_company, r.requester))
  ) then
    v_fresh := false;
  end if;

  return case when v_fresh then 'fresh' else 'retained' end;
end $$;

-- Compute real preflight blockers for a company/agent adoption.
create function atum_private.company_s2_adoption_blockers(
  p_company uuid, p_agent uuid, p_executor uuid, p_mode text,
  p_computer uuid, p_incarnation uuid, p_model_alias text
) returns text[]
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_blockers text[] := '{}'::text[];
  v_cap jsonb;
  v_cutover_blockers text[];
  v_has_runtime boolean;
  v_pol atum_private.company_funding_policy;
  v_s2p atum_private.company_s2_policy;
  v_serving boolean := atum_private.company_s2_cutover_serving(p_agent);
begin
  if atum_private.company_s2_rollout_held(p_company, null) then
    return array['app_review_hold'];
  end if;

  if not exists (
    select 1 from atum_private.company_workspaces w
    join atum.principals p on p.id = w.principal
    where w.principal = p_company and w.retired_at is null and p.kind = 'organization' and p.state = 'active'
  ) then
    v_blockers := array_append(v_blockers, 'company_unavailable');
  end if;

  if not exists (
    select 1 from atum_private.company_ai_agents a
    join atum.matrix_agents m on m.owner = a.company and m.principal = a.agent
    where a.company = p_company and a.agent = p_agent and a.executor = p_executor and a.enabled
  ) then
    v_blockers := array_append(v_blockers, 'identity_unbound');
  end if;

  if not v_serving and not exists (
    select 1 from atum_private.cloud_enrollments e
    where e.owner = p_company and e.agent = p_agent and e.executor = p_executor
      and e.kind = 'company_ai' and e.state = 'active' and e.trust = 'trusted'
  ) then
    v_blockers := array_append(v_blockers, 'enrollment_not_trusted');
  end if;

  if not exists (
    select 1 from atum_private.company_ai_agents a
    where a.company = p_company and a.agent = p_agent and a.executor = p_executor and a.enabled and a.state = 'ready'
  ) then
    v_blockers := array_append(v_blockers, 'agent_not_ready');
  end if;

  if not exists (
    select 1 from atum_private.company_channels ch
    join atum_private.company_channel_rooms cr on cr.company = ch.company and cr.channel = ch.id
    where ch.company = p_company and ch.system_key = 'default'
      and ch.state = 'active' and ch.visibility = 'public'
      and cr.room is not null
  ) then
    v_blockers := array_append(v_blockers, 'default_room_missing');
  end if;

  select * into v_pol from atum_private.company_funding_policy where company = p_company;
  if v_pol.company is null then
    v_blockers := array_append(v_blockers, 'funding_policy_missing');
  else
    if not v_pol.enabled then
      v_blockers := array_append(v_blockers, 'funding_disabled');
    end if;
    if v_pol.task_limit <= 0 or v_pol.company_daily_limit_micro_protons is null
      or v_pol.company_daily_limit_micro_protons <= 0
      or v_pol.requester_daily_limit_micro_protons is null
      or v_pol.requester_daily_limit_micro_protons <= 0 then
      v_blockers := array_append(v_blockers, 'funding_caps_missing');
    end if;
  end if;

  if exists (select 1 from atum_private.hermes_payer_stops ps where ps.payer = p_company) then
    v_blockers := array_append(v_blockers, 'payer_stopped');
  end if;

  if atum_private.company_s2_model_alias(p_company) is distinct from p_model_alias then
    v_blockers := array_append(v_blockers, 'model_alias_not_allowed');
  end if;

  select * into v_s2p from atum_private.company_s2_policy where company = p_company;
  if v_s2p.company is null or not v_s2p.shared or v_s2p.model_alias is distinct from p_model_alias then
    v_blockers := array_append(v_blockers, 's2_policy_not_enabled');
  elsif p_mode = 'retained' and v_s2p.retention <> 'retain_in_place' then
    v_blockers := array_append(v_blockers, 'retention_undecided');
  end if;

  v_cap := atum_private.company_s2_host_capacity_status(p_computer, p_incarnation, p_agent);
  if (v_cap->>'registered')::boolean is not true then
    v_blockers := array_append(v_blockers, 'host_unregistered');
  elsif (v_cap->>'available')::boolean is not true then
    v_blockers := array_append(v_blockers, 'host_capacity_exhausted');
  end if;

  select exists (select 1 from atum_private.agent_runtime r where r.agent = p_agent) into v_has_runtime;
  if v_has_runtime and not atum_private.agent_ratelimit_verified(p_agent) then
    v_blockers := array_append(v_blockers, 'ratelimit_pending');
  end if;

  if exists (select from atum_private.company_private_cos_identity_jobs j
      join atum_private.agent_runtime r on r.agent=j.agent
      where j.company=p_company and not atum_private.company_s2_rollout_held(p_company,j.member)
        and (r.state='moving' or (r.runtime='hermes' and r.desired<>'stopped'))) then
    v_blockers := array_append(v_blockers,'legacy_pair_runtime_active');
  end if;
  if v_serving then
    -- A prior 0655 switch revoked its enrollment. Require the actual retained
    -- cutover, executor, MAS operation, and the same live fenced placement.
    if not exists (select from atum_private.company_runtime_cutovers c
      join atum_private.agent_runtime r on r.agent=c.agent and r.owner=c.company
      join atum.matrix_executors x on x.agent=c.agent and x.id=c.executor
      join atum_private.company_ai_session_operations op on op.operation=c.legacy_operation
        and op.executor=x.id and op.session_id=c.legacy_session_id and op.state='revoked'
      join atum_private.cloud_enrollments e on e.owner=c.company and e.agent=c.agent
        and e.executor=c.executor and e.kind='company_ai' and e.state='revoked'
      where c.agent=p_agent and c.company=p_company and c.executor=p_executor
        and c.kind='company' and c.state='serving' and x.state='revoked'
        and r.runtime='hermes' and r.state='active' and r.desired='running'
        and r.computer=p_computer and r.incarnation=p_incarnation
        and r.manifest->>'placementMode'='retained' and r.manifest->>'retainedDigest'=c.retained_digest
        and r.manifest->'fence' @> '{"oldMasSessionRevokeReadbackVerified":true,"legacyHomeFencedVerified":true}'::jsonb
        and atum_private.company_s2_audience_live(c.agent)) then
      v_blockers := array_append(v_blockers,'serving_proof_missing');
    end if;
  elsif p_mode = 'retained' then
    v_cutover_blockers := atum_private.company_cutover_blockers(p_company, p_agent, 'company', p_executor);
    select array_agg(distinct b order by b) into v_blockers
      from unnest(v_blockers || coalesce(v_cutover_blockers, '{}'::text[])) b;
  else
    select coalesce(array_agg(distinct b order by b), '{}'::text[]) into v_blockers
      from unnest(v_blockers) b;
  end if;

  return coalesce(v_blockers, '{}'::text[]);
end $$;

-- Check complete drain/quiescence across shared company agent AND all non-held legacy pairs.
create function atum_private.company_s2_adoption_drain_blockers(p_company uuid, p_agent uuid) returns text[]
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_blockers text[] := '{}'::text[];
  v_executors uuid[];
  v_agents uuid[];
begin
  select coalesce(array_agg(distinct x.executor), '{}'::uuid[]),
         coalesce(array_agg(distinct x.agent), '{}'::uuid[])
  into v_executors, v_agents
  from (
    select a.executor, a.agent from atum_private.company_ai_agents a
    where a.company = p_company and a.agent = p_agent
    union all
    select j.executor, j.agent from atum_private.company_private_cos_identity_jobs j
    where j.company = p_company
      and not atum_private.company_s2_rollout_held(p_company, j.member)
  ) x;

  if exists (
    select 1 from atum_private.company_ai_leases l
    where l.executor = any(v_executors) and l.expires_at > clock_timestamp()
  ) or exists (
    select 1 from atum_private.matrix_executor_leases ml
    where ml.agent = any(v_agents) and ml.expires_at > clock_timestamp()
  ) then
    v_blockers := array_append(v_blockers, 'live_legacy_lease');
  end if;

  if exists (
    select 1 from atum_private.company_ai_runs r
    where r.company = p_company
      -- 0655 company_cutover_quiescent separately checks every shared run,
      -- including its narrow completed/published/settled exception for uncertain.
      and r.agent <> p_agent and not atum_private.company_s2_rollout_held(p_company, r.requester)
      and r.state not in ('published', 'cancelled', 'stopped', 'failed')
  ) then
    v_blockers := array_append(v_blockers, 'active_legacy_runs');
  end if;

  if exists (
    select 1 from atum_private.company_funding_reservations fr
    join ledger.holds h on h.id = fr.hold
    where fr.company = p_company and fr.agent = any(v_agents) and h.state = 'open'
      and not exists (select 1 from atum_private.company_turns t where t.funding_reservation = fr.id)
  ) then
    v_blockers := array_append(v_blockers, 'open_legacy_holds');
  end if;

  if exists (
    select 1 from atum_private.cloud_agent_queue q
    where q.agent_principal = any(v_agents) and q.state not in ('done', 'dropped')
  ) then
    v_blockers := array_append(v_blockers, 'pending_legacy_queue');
  end if;

  if exists (
    select 1 from atum_private.cloud_agent_outbox o
    where o.agent_principal = any(v_agents) and o.state not in ('published', 'superseded')
  ) then
    v_blockers := array_append(v_blockers, 'pending_legacy_outbox');
  end if;

  if exists (
    select 1 from atum.matrix_invocations inv
    where inv.agent = any(v_agents) and inv.state <> 'completed'
  ) then
    v_blockers := array_append(v_blockers, 'pending_legacy_invocations');
  end if;

  if exists (
    select 1 from atum_private.company_ai_session_operations op
    where op.executor = any(v_executors) and op.state in ('pending', 'uncertain')
  ) then
    v_blockers := array_append(v_blockers, 'pending_legacy_session_ops');
  end if;

  if exists (select from atum_private.s2_company_turn_receipts where payer=p_company
      and agent=p_agent and completed_at is null and not expired) then
    v_blockers := array_append(v_blockers, 'pending_pilot_turns');
  end if;
  if exists (select from atum_private.company_turns t where t.company=p_company and t.agent=any(v_agents)
    and (t.state in ('open','closing') or t.disposition='pending'
      or (t.disposition in ('reply','notice') and t.window_expires_at>clock_timestamp()))) then
    v_blockers := array_append(v_blockers, 'pending_turns');
  end if;
  if exists (select from atum_private.company_private_cos_greetings g where g.company=p_company
      and g.state='publishing' and not atum_private.company_s2_rollout_held(p_company,g.member)) then
    v_blockers := array_append(v_blockers, 'pending_greeting');
  end if;
  return v_blockers;
end $$;

create function atum_private.company_s2_adoption_view(a atum_private.company_s2_adoptions) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_cutover text;
  v_admitted boolean := false;
  v_rt jsonb;
  v_active_pairs integer := 0;
  v_retired_pairs integer := 0;
  v_td_pending integer := 0;
  v_td_complete integer := 0;
  v_purged_pairs integer := 0;
  v_held boolean := atum_private.company_s2_rollout_held(a.company, null);
begin
  select c.state into v_cutover from atum_private.company_runtime_cutovers c where c.agent = a.agent;
  if to_regclass('atum_private.company_agent_room_manifests') is not null then
    select coalesce((select mf.admitted_at is not null from atum_private.company_agent_room_manifests mf
      where mf.agent = a.agent and mf.company = a.company), false) into v_admitted;
  end if;
  select jsonb_build_object('runtime',r.runtime,'state',r.state,'desired',r.desired,'generation',r.generation) into v_rt
    from atum_private.agent_runtime r where r.agent = a.agent;

  select
    count(*) filter (where p.state in ('uncreated', 'preparing', 'ready'))::integer,
    count(*) filter (where p.state = 'retired')::integer,
    count(*) filter (where p.state = 'purged')::integer
  into v_active_pairs, v_retired_pairs, v_purged_pairs
  from atum_private.company_private_cos_pairs p
  where p.company = a.company and not atum_private.company_s2_rollout_held(a.company, p.member);

  select
    count(*) filter (where j.teardown_state in ('pending', 'revoking'))::integer,
    count(*) filter (where j.teardown_state = 'complete')::integer
  into v_td_pending, v_td_complete
  from atum_private.company_private_cos_identity_jobs j
  where j.company = a.company and j.state = 'retired'
    and not atum_private.company_s2_rollout_held(a.company, j.member);

  return jsonb_build_object(
    'schemaVersion', 1,
    'companyId', a.company,
    'agentPrincipal', a.agent,
    'executorId', a.executor,
    'held', v_held,
    'mode', a.mode,
    'state', a.state,
    'modelAlias', a.model_alias,
    'defaultChannelId', a.default_channel,
    'defaultRoomId', a.default_room,
    'targetComputer', a.target_computer,
    'targetIncarnation', a.target_incarnation,
    'fundingInitialized', a.funding_initialized,
    'fundingSnapshot', a.funding_snapshot,
    'cutoverState', v_cutover,
    'manifestAdmitted', v_admitted,
    'ratelimitVerified', atum_private.agent_ratelimit_verified(a.agent),
    'switchedAt', a.switched_at,
    'abortedAt', a.aborted_at,
    'abortReason', a.abort_reason,
    'repairReason', a.repair_reason,
    'legacyPairs', jsonb_build_object(
      'active', v_active_pairs,
      'retired', v_retired_pairs,
      'teardownPending', v_td_pending,
      'teardownComplete', v_td_complete,
      'purged', v_purged_pairs
    ),
    'runtime', v_rt,
    'inventory', a.inventory || jsonb_build_object('retainedDigest',
       (select c.retained_digest from atum_private.company_runtime_cutovers c
         where c.company=a.company and c.agent=a.agent and a.mode='retained')),
    'updatedAt', a.updated_at
  );
end $$;

create function atum_private.company_s2_adoption_append_history(
  p_history jsonb, p_step text, p_from text, p_to text, p_detail text default null
) returns jsonb
language sql volatile security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(p_history, '[]'::jsonb) || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
    'step', p_step, 'from', p_from, 'to', p_to, 'detail', p_detail, 'at', clock_timestamp()
  )))
$$;

-- Controller credential verification RPC for Shell adoption routes (read-only).
create function atum.company_s2_adoption_controller_verify(
  p_controller uuid, p_credential_digest text
) returns boolean
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_controller is null or coalesce(p_credential_digest, '') !~ '^[a-f0-9]{64}$'
    or not atum_private.cloud_controller_current(p_controller, p_credential_digest)
  then
    raise exception 'matrix_denied';
  end if;
  return true;
end $$;

-- Register / update host capacity bound for S2 placement.
create function atum.company_s2_host_capacity_set(
  p_computer uuid, p_incarnation uuid, p_max_agents integer
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_cap jsonb;
begin
  if p_computer is null or p_incarnation is null or p_max_agents is null
    or p_max_agents not between 1 and 10000 then
    raise exception 'matrix_invalid';
  end if;
  if not exists (
    select 1 from atum_private.agent_runtime_hosts h
    where h.computer = p_computer and h.incarnation = p_incarnation
  ) then
    raise exception 'runtime_host_denied';
  end if;
  insert into atum_private.company_s2_host_capacities(computer, incarnation, max_agents, updated_at)
    values (p_computer, p_incarnation, p_max_agents, clock_timestamp())
  on conflict (computer, incarnation) do update
    set max_agents = excluded.max_agents, updated_at = clock_timestamp();
  v_cap := atum_private.company_s2_host_capacity_status(p_computer, p_incarnation, null);
  return jsonb_build_object(
    'schemaVersion', 1,
    'computer', p_computer,
    'incarnation', p_incarnation,
    'maxAgents', (v_cap->>'maxAgents')::integer,
    'activeAgents', (v_cap->>'activeAgents')::integer,
    'availableSlots', (v_cap->>'availableSlots')::integer
  );
end $$;

-- Explicit standalone funding cap initialization RPC (preserves caps, disabled funding, payer stops).
create function atum.company_s2_adoption_funding_initialize(p_company uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_company is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for share;
  if not found then raise exception 'matrix_denied'; end if;
  if atum_private.company_s2_rollout_held(p_company, null) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;
  return atum_private.company_funding_policy_initialize(p_company, true);
end $$;

-- Strictly read-only status projection (zero DB writes, safe for held companies).
create function atum.company_s2_adoption_status(p_company uuid, p_agent uuid default null) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.company_s2_adoptions;
  v_agent uuid;
  v_executor uuid;
  v_held boolean;
  v_mode text;
  v_pol atum_private.company_funding_policy;
  v_payer_stopped boolean;
  v_active_pairs integer := 0;
  v_retired_pairs integer := 0;
  v_purged_pairs integer := 0;
  v_cutover text;
begin
  if p_company is null then raise exception 'matrix_invalid'; end if;
  v_held := atum_private.company_s2_rollout_held(p_company, null);

  select * into a from atum_private.company_s2_adoptions
    where company = p_company and (p_agent is null or agent = p_agent);
  if found then
    return atum_private.company_s2_adoption_view(a);
  end if;

  select ai.agent, ai.executor into v_agent, v_executor
  from atum_private.company_ai_agents ai
  where ai.company = p_company and (p_agent is null or ai.agent = p_agent);

  if p_agent is not null and v_agent is null then
    raise exception 'matrix_not_found';
  end if;

  select * into v_pol from atum_private.company_funding_policy where company = p_company;
  select exists (select 1 from atum_private.hermes_payer_stops ps where ps.payer = p_company) into v_payer_stopped;
  select c.state into v_cutover from atum_private.company_runtime_cutovers c where c.agent = v_agent;

  select
    count(*) filter (where p.state in ('uncreated', 'preparing', 'ready'))::integer,
    count(*) filter (where p.state = 'retired')::integer,
    count(*) filter (where p.state = 'purged')::integer
  into v_active_pairs, v_retired_pairs, v_purged_pairs
  from atum_private.company_private_cos_pairs p
  where p.company = p_company and not atum_private.company_s2_rollout_held(p_company, p.member);

  if not v_held and v_agent is not null then
    v_mode := atum_private.company_s2_adoption_detect_mode(p_company, v_agent);
  end if;

  return jsonb_build_object(
    'schemaVersion', 1,
    'companyId', p_company,
    'agentPrincipal', v_agent,
    'executorId', v_executor,
    'held', v_held,
    'mode', v_mode,
    'state', 'unplanned',
    'modelAlias', atum_private.company_s2_model_alias(p_company),
    'defaultChannelId', null,
    'defaultRoomId', null,
    'targetComputer', null,
    'targetIncarnation', null,
    'fundingInitialized', v_pol.company is not null
      and v_pol.company_daily_limit_micro_protons is not null
      and v_pol.requester_daily_limit_micro_protons is not null,
    'fundingSnapshot', jsonb_build_object(
      'present', v_pol.company is not null,
      'enabled', coalesce(v_pol.enabled, false),
      'payerStopped', v_payer_stopped,
      'taskLimit', v_pol.task_limit,
      'companyDailyLimitMicroProtons', v_pol.company_daily_limit_micro_protons,
      'requesterDailyLimitMicroProtons', v_pol.requester_daily_limit_micro_protons
    ),
    'cutoverState', v_cutover,
    'manifestAdmitted', false,
    'ratelimitVerified', case when v_agent is not null then atum_private.agent_ratelimit_verified(v_agent) else false end,
    'switchedAt', null,
    'abortedAt', null,
    'abortReason', null,
    'repairReason', null,
    'legacyPairs', jsonb_build_object(
      'active', v_active_pairs,
      'retired', v_retired_pairs,
      'teardownPending', 0,
      'teardownComplete', 0,
      'purged', v_purged_pairs
    ),
    'runtime', (select jsonb_build_object('runtime',r.runtime,'state',r.state,'desired',r.desired,'generation',r.generation)
      from atum_private.agent_runtime r where r.agent = v_agent and r.owner=p_company),
    'inventory', jsonb_build_object(
      'blockers', case when v_held then jsonb_build_array('app_review_hold')
        when v_agent is null then jsonb_build_array('identity_unbound')
        else to_jsonb(atum_private.company_s2_adoption_blockers(
          p_company, v_agent, v_executor, v_mode, null, null,
          coalesce(atum_private.company_s2_model_alias(p_company), 'nguyet-thuc')
        )) end
    ),
    'updatedAt', null
  );
end $$;

-- Step 1: Plan resumable adoption (detects fresh vs retained authoritatively, optionally
-- initializes missing bounded funding caps, records inventory & blockers).
create function atum.company_s2_adoption_plan(
  p_company uuid, p_agent uuid, p_input jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.company_s2_adoptions;
  ai atum_private.company_ai_agents;
  pol atum_private.company_funding_policy;
  v_computer uuid;
  v_incarnation uuid;
  v_image text;
  v_home_root text;
  v_cred_binding text;
  v_started_by text;
  v_model_alias text;
  v_init_funding boolean := false;
  v_funding_res jsonb;
  v_mode text;
  v_blockers text[];
  v_cap jsonb;
  v_payer_stopped boolean;
  v_funding_snap jsonb;
  v_inventory jsonb;
  v_legacy_pairs integer;
begin
  if p_company is null or p_agent is null or p_input is null or jsonb_typeof(p_input) <> 'object'
    or not coalesce(atum_private.json_keys_exact(
      p_input,
      array['schemaVersion', 'startedBy', 'computer', 'incarnation', 'image', 'homeRoot', 'credentialBinding'],
      array['modelAlias', 'initializeMissingFunding']
    ), false)
    or p_input->'schemaVersion' <> '1'::jsonb
    or jsonb_typeof(p_input->'startedBy') <> 'string'
    or length(btrim(p_input->>'startedBy')) not between 1 and 128
    or not atum_private.json_uuid(p_input->'computer')
    or not atum_private.json_uuid(p_input->'incarnation')
    or jsonb_typeof(p_input->'image') <> 'string' or length(btrim(p_input->>'image')) not between 1 and 512
    or jsonb_typeof(p_input->'homeRoot') <> 'string' or length(btrim(p_input->>'homeRoot')) not between 1 and 512
    or jsonb_typeof(p_input->'credentialBinding') <> 'string' or length(btrim(p_input->>'credentialBinding')) not between 1 and 512
    or (p_input ? 'modelAlias' and (jsonb_typeof(p_input->'modelAlias') <> 'string' or length(btrim(p_input->>'modelAlias')) not between 1 and 128))
    or (p_input ? 'initializeMissingFunding' and jsonb_typeof(p_input->'initializeMissingFunding') <> 'boolean')
  then
    raise exception 'matrix_invalid';
  end if;

  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for share;
  if not found then raise exception 'matrix_denied'; end if;
  if atum_private.company_s2_rollout_held(p_company, null) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.answering:' || p_agent::text, 0));
  if not atum_private.agent_runtime_owner_serial(p_company) then raise exception 'matrix_denied'; end if;

  select * into ai from atum_private.company_ai_agents where company = p_company and agent = p_agent for share;
  if not found then raise exception 'matrix_not_found'; end if;

  v_computer := (p_input->>'computer')::uuid;
  v_incarnation := (p_input->>'incarnation')::uuid;
  v_image := btrim(p_input->>'image');
  v_home_root := btrim(p_input->>'homeRoot');
  v_cred_binding := btrim(p_input->>'credentialBinding');
  v_started_by := btrim(p_input->>'startedBy');
  v_model_alias := coalesce(nullif(btrim(p_input->>'modelAlias'), ''), 'nguyet-thuc');
  v_init_funding := coalesce((p_input->>'initializeMissingFunding')::boolean, false);

  select * into a from atum_private.company_s2_adoptions where company = p_company for update;
  if found and (a.agent <> p_agent or a.state not in ('planned', 'aborted')) then
    raise exception 'company_adoption_state_invalid' using errcode = '55000', detail = a.state;
  end if;

  if v_init_funding then
    v_funding_res := atum_private.company_funding_policy_initialize(p_company, true);
  end if;

  select * into pol from atum_private.company_funding_policy where company = p_company;
  select exists (select 1 from atum_private.hermes_payer_stops ps where ps.payer = p_company) into v_payer_stopped;
  v_funding_snap := jsonb_build_object(
    'present', pol.company is not null,
    'enabled', coalesce(pol.enabled, false),
    'payerStopped', v_payer_stopped,
    'taskLimit', pol.task_limit,
    'companyDailyLimitMicroProtons', pol.company_daily_limit_micro_protons,
    'requesterDailyLimitMicroProtons', pol.requester_daily_limit_micro_protons,
    'revision', coalesce(pol.revision, 0)
  );

  v_mode := atum_private.company_s2_adoption_detect_mode(p_company, p_agent);
  v_cap := atum_private.company_s2_host_capacity_status(v_computer, v_incarnation, p_agent);
  v_blockers := atum_private.company_s2_adoption_blockers(
    p_company, p_agent, ai.executor, v_mode, v_computer, v_incarnation, v_model_alias
  );
  select count(*)::integer into v_legacy_pairs
  from atum_private.company_private_cos_pairs p
  where p.company = p_company and p.state in ('uncreated', 'preparing', 'ready')
    and not atum_private.company_s2_rollout_held(p_company, p.member);

  v_inventory := jsonb_build_object(
    'mode', v_mode,
    'reuseServing', atum_private.company_s2_cutover_serving(p_agent),
    'priorEvidenceId', (select r.manifest#>>'{fence,evidenceId}' from atum_private.agent_runtime r
      where r.owner=p_company and r.agent=p_agent and atum_private.company_s2_cutover_serving(p_agent)),
    'blockers', to_jsonb(v_blockers),
    'hostCapacity', v_cap,
    'activeLegacyPairs', v_legacy_pairs,
    'hasPendingChannelWelcome', exists (
      select 1 from atum_private.company_onboarding_welcomes w
      where w.company = p_company and w.agent = p_agent and w.state = 'pending'
    ),
    'plannedAt', clock_timestamp()
  );

  insert into atum_private.company_s2_adoptions(
    company, agent, executor, mode, state,
    target_computer, target_incarnation, target_image, target_home_root, target_credential_binding,
    default_channel, default_room, model_alias,
    funding_initialized, funding_snapshot, inventory,
    aborted_at, abort_reason, legacy_pairs_total, started_by, history
  ) values (
    p_company, p_agent, ai.executor, v_mode, 'planned',
    v_computer, v_incarnation, v_image, v_home_root, v_cred_binding,
    null, null, v_model_alias,
    coalesce((v_funding_res->>'changed')::boolean, false), v_funding_snap, v_inventory,
    null, null, v_legacy_pairs, v_started_by,
    atum_private.company_s2_adoption_append_history('[]'::jsonb, 'plan', 'unplanned', 'planned', v_mode)
  )
  on conflict (company, agent) do update set
    executor = excluded.executor,
    mode = excluded.mode,
    state = 'planned',
    target_computer = excluded.target_computer,
    target_incarnation = excluded.target_incarnation,
    target_image = excluded.target_image,
    target_home_root = excluded.target_home_root,
    target_credential_binding = excluded.target_credential_binding,
    default_channel = null,
    default_room = null,
    model_alias = excluded.model_alias,
    funding_initialized = atum_private.company_s2_adoptions.funding_initialized or excluded.funding_initialized,
    funding_snapshot = excluded.funding_snapshot,
    inventory = excluded.inventory,
    aborted_at = null,
    abort_reason = null,
    legacy_pairs_total = excluded.legacy_pairs_total,
    started_by = excluded.started_by,
    updated_at = clock_timestamp(),
    history = atum_private.company_s2_adoption_append_history(
      atum_private.company_s2_adoptions.history, 'plan', atum_private.company_s2_adoptions.state, 'planned', excluded.mode
    )
  returning * into a;

  return atum_private.company_s2_adoption_view(a);
end $$;

-- Step 2: Serialize against ensure, freeze all new legacy intake/leases/provisioning/
-- greeting/publishing, configure target runtime, and prepare cutover (for retained).
create function atum.company_s2_adoption_freeze(p_company uuid, p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.company_s2_adoptions;
  r atum_private.agent_runtime;
  v_channel uuid;
  v_room text;
  v_blockers text[];
  v_hard_blockers text[];
  v_cutover atum_private.company_runtime_cutovers;
begin
  if p_company is null or p_agent is null then raise exception 'matrix_invalid'; end if;
  -- Serialize against company_private_cos_ensure and workspace ownership changes.
  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  if atum_private.company_s2_rollout_held(p_company, null) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.answering:' || p_agent::text, 0));
  if not atum_private.agent_runtime_owner_serial(p_company) then raise exception 'matrix_denied'; end if;

  -- Ensure manifest row exists (with admitted_at = NULL) and lock it in the same lock order as ensure.
  insert into atum_private.company_agent_room_manifests(agent, company, admitted_at, manifest_revision)
    values (p_agent, p_company, null, 1)
  on conflict (agent) do nothing;
  perform 1 from atum_private.company_agent_room_manifests where company = p_company for update;

  select * into a from atum_private.company_s2_adoptions where company = p_company and agent = p_agent for update;
  if not found then raise exception 'company_adoption_not_planned' using errcode = '55000'; end if;
  if a.state = 'freezing' then
    return atum_private.company_s2_adoption_view(a);
  end if;
  if a.state <> 'planned' then
    raise exception 'company_adoption_state_invalid' using errcode = '55000', detail = a.state;
  end if;

  -- Serialize reservations on different companies targeting the same host.
  perform 1 from atum_private.company_s2_host_capacities
    where computer=a.target_computer and incarnation=a.target_incarnation for update;
  -- Do not strand an outstanding legacy operation behind the issuance fence.
  v_blockers := array_remove(atum_private.company_s2_adoption_drain_blockers(p_company,p_agent),'live_legacy_lease');
  if cardinality(v_blockers)>0 then
    raise exception 'company_adoption_drain_pending' using errcode='55000', detail=array_to_string(v_blockers, ',');
  end if;
  if (a.inventory->>'reuseServing')::boolean is distinct from atum_private.company_s2_cutover_serving(p_agent)
      or atum_private.company_s2_adoption_detect_mode(p_company,p_agent) <> a.mode
      or exists (select from atum_private.company_agent_room_manifests where company=p_company and admitted_at is not null)
  then
    raise exception 'company_adoption_blocked' using errcode='55000', detail='replan_required';
  end if;
  -- Re-check preflight blockers (ratelimit_pending may be resolved after configure, before begin_switch).
  v_blockers := atum_private.company_s2_adoption_blockers(
    p_company, p_agent, a.executor, a.mode, a.target_computer, a.target_incarnation, a.model_alias
  );
  select coalesce(array_agg(b order by b), '{}'::text[]) into v_hard_blockers
    from unnest(v_blockers) b where b <> 'ratelimit_pending';
  if cardinality(v_hard_blockers) > 0 then
    raise exception 'company_adoption_blocked'
      using errcode = '55000', detail = array_to_string(v_hard_blockers, ',');
  end if;

  select ch.id, cr.room into v_channel, v_room
  from atum_private.company_channels ch
  join atum_private.company_channel_rooms cr on cr.company = ch.company and cr.channel = ch.id
  where ch.company = p_company and ch.system_key = 'default'
    and ch.state = 'active' and ch.visibility = 'public' and cr.room is not null;
  if v_channel is null or v_room is null then
    raise exception 'company_adoption_blocked' using errcode = '55000', detail = 'default_room_missing';
  end if;

  -- Flip adoption state to `freezing` FIRST so all legacy freeze triggers engage atomically.
  update atum_private.company_s2_adoptions
    set state = 'freezing',
        default_channel = v_channel,
        default_room = v_room,
        updated_at = clock_timestamp(),
        history = atum_private.company_s2_adoption_append_history(history, 'freeze', state, 'freezing', a.mode)
    where company = p_company and agent = p_agent
    returning * into a;

  if (a.inventory->>'reuseServing')::boolean then
    perform atum_private.company_s2_binding(p_agent,true);
    perform atum_private.company_cutover_quiescent(p_agent,false,null);
  elsif a.mode = 'fresh' then
    perform atum_private.company_fresh_empty(p_company, p_agent);
    perform atum.agent_runtime_configure(
      p_company, p_agent, a.target_computer, a.target_incarnation,
      a.target_image, a.target_home_root, a.target_credential_binding
    );
    select * into strict r from atum_private.agent_runtime where owner = p_company and agent = p_agent for update;
    if r.runtime <> 'controller' or r.state <> 'active' then
      raise exception 'company_adoption_state_invalid' using errcode = '55000', detail = 'runtime_not_controller';
    end if;
    update atum_private.agent_runtime set desired = 'stopped', updated_at = clock_timestamp() where agent = p_agent;
  else
    select * into v_cutover from atum_private.company_runtime_cutovers where agent = p_agent;
    if not found or v_cutover.state in ('aborted_recovery_needed', 'aborted_recovery_blocked') then
      perform atum.company_runtime_cutover_plan(p_company, p_agent);
    end if;
    perform atum.company_runtime_cutover_prepare(
      p_company, p_agent, a.target_computer, a.target_incarnation,
      a.target_image, a.target_home_root, a.target_credential_binding
    );
  end if;

  return atum_private.company_s2_adoption_view(a);
end $$;

-- Step 3: Verify complete drain/settlement across shared bot + all non-held legacy pairs,
-- then quiesce cutover (retained) or re-verify fresh empty + quiescence (fresh).
create function atum.company_s2_adoption_drain(p_company uuid, p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.company_s2_adoptions;
  v_drain text[];
begin
  if p_company is null or p_agent is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for share;
  if not found then raise exception 'matrix_denied'; end if;
  if atum_private.company_s2_rollout_held(p_company, null) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.answering:' || p_agent::text, 0));
  if not atum_private.agent_runtime_owner_serial(p_company) then raise exception 'matrix_denied'; end if;

  select * into a from atum_private.company_s2_adoptions where company = p_company and agent = p_agent for update;
  if not found then raise exception 'company_adoption_not_planned' using errcode = '55000'; end if;
  if a.state = 'drained' then
    return atum_private.company_s2_adoption_view(a);
  end if;
  if a.state <> 'freezing' then
    raise exception 'company_adoption_state_invalid' using errcode = '55000', detail = a.state;
  end if;

  v_drain := atum_private.company_s2_adoption_drain_blockers(p_company, p_agent);
  if cardinality(v_drain) > 0 then
    raise exception 'company_adoption_drain_pending'
      using errcode = '55000', detail = array_to_string(v_drain, ',');
  end if;

  if (a.inventory->>'reuseServing')::boolean then
    perform atum_private.company_cutover_quiescent(p_agent,false,null);
  elsif a.mode = 'fresh' then
    perform atum_private.company_fresh_empty(p_company, p_agent);
    perform atum_private.company_cutover_quiescent(p_agent, false, null);
  else
    perform atum.company_runtime_cutover_quiesce(p_company, p_agent);
  end if;

  update atum_private.company_s2_adoptions
    set state = 'drained',
        updated_at = clock_timestamp(),
        history = atum_private.company_s2_adoption_append_history(history, 'drain', state, 'drained', null)
    where company = p_company and agent = p_agent
    returning * into a;

  return atum_private.company_s2_adoption_view(a);
end $$;

-- Step 4: Begin move handover (requires verified rate-limit override receipt & host capacity).
-- For retained mode, caller subsequently runs 0655 legacy session revocation + MAS readback.
create function atum.company_s2_adoption_begin_switch(p_company uuid, p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.company_s2_adoptions;
  r atum_private.agent_runtime;
  v_cap jsonb;
  v_drain text[];
begin
  if p_company is null or p_agent is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  if atum_private.company_s2_rollout_held(p_company, null) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.answering:' || p_agent::text, 0));
  if not atum_private.agent_runtime_owner_serial(p_company) then raise exception 'matrix_denied'; end if;

  select * into a from atum_private.company_s2_adoptions where company = p_company and agent = p_agent for update;
  if not found then raise exception 'company_adoption_not_planned' using errcode = '55000'; end if;
  if a.state = 'switching' then
    return atum_private.company_s2_adoption_view(a);
  end if;
  if a.state <> 'drained' then
    raise exception 'company_adoption_state_invalid' using errcode = '55000', detail = a.state;
  end if;

  if not atum_private.agent_ratelimit_verified(p_agent) then
    raise exception 'runtime_ratelimit_pending' using errcode = '55000';
  end if;

  v_cap := atum_private.company_s2_host_capacity_status(a.target_computer, a.target_incarnation, p_agent);
  if (v_cap->>'available')::boolean is not true then
    raise exception 'company_adoption_blocked' using errcode = '55000', detail = 'host_capacity_exhausted';
  end if;

  v_drain := atum_private.company_s2_adoption_drain_blockers(p_company, p_agent);
  if cardinality(v_drain) > 0 then
    raise exception 'company_adoption_drain_pending'
      using errcode = '55000', detail = array_to_string(v_drain, ',');
  end if;

  if (a.inventory->>'reuseServing')::boolean then
    perform atum_private.company_s2_binding(p_agent,true);
  elsif a.mode = 'fresh' then
    select * into strict r from atum_private.agent_runtime where owner = p_company and agent = p_agent for update;
    perform atum.company_runtime_fresh_begin(p_company, p_agent, r.generation);
  else
    perform atum.company_runtime_cutover_begin(p_company, p_agent);
  end if;

  update atum_private.company_s2_adoptions
    set state = 'switching',
        updated_at = clock_timestamp(),
        history = atum_private.company_s2_adoption_append_history(history, 'begin_switch', state, 'switching', a.mode)
    where company = p_company and agent = p_agent
    returning * into a;

  return atum_private.company_s2_adoption_view(a);
end $$;

-- Step 5: Atomic single-authority switch (point of no return).
--   * Fresh: calls M0532 company_runtime_fresh_finish AND atomically establishes S2 partition +
--     serving cutover record (NEVER inserts serving directly from a run count).
--   * Retained: requires session_revoked + calls M0655 company_runtime_cutover_finish (NEVER
--     imports old private history into the shared profile).
--   * Flips multi-room manifest admission ONCE, mints fresh DM incarnations for active non-held
--     members, suppresses pending legacy channel welcomes (fresh), and retires all non-held
--     legacy pairs via financial close + session/executor revocation + teardown receipts.
create function atum.company_s2_adoption_commit_switch(
  p_company uuid, p_agent uuid, p_fence jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.company_s2_adoptions;
  r atum_private.agent_runtime;
  c atum_private.company_runtime_cutovers;
  v_retained jsonb;
  v_cap jsonb;
  v_ch_room_id uuid;
  v_pair record;
  v_total integer := 0;
  v_retired integer := 0;
  v_now timestamptz := clock_timestamp();
begin
  if p_company is null or p_agent is null or p_fence is null or jsonb_typeof(p_fence) <> 'object'
    or jsonb_typeof(p_fence->'evidenceId') is distinct from 'string'
    or length(btrim(p_fence->>'evidenceId')) not between 1 and 200
  then
    raise exception 'matrix_invalid';
  end if;

  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  if atum_private.company_s2_rollout_held(p_company, null) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.answering:' || p_agent::text, 0));
  if not atum_private.agent_runtime_owner_serial(p_company) then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.company_agent_room_manifests where company = p_company for update;

  select * into a from atum_private.company_s2_adoptions where company = p_company and agent = p_agent for update;
  if not found then raise exception 'company_adoption_not_planned' using errcode = '55000'; end if;

  if a.state = 'adopted' then
    if a.fence_evidence is distinct from p_fence then
      raise exception 'matrix_request_conflict' using errcode = 'PT409';
    end if;
    return atum_private.company_s2_adoption_view(a);
  end if;

  if a.state <> 'switching' then
    raise exception 'company_adoption_state_invalid' using errcode = '55000', detail = a.state;
  end if;

  if cardinality(atum_private.company_s2_adoption_drain_blockers(p_company,p_agent))>0 then
    raise exception 'company_adoption_drain_pending' using errcode='55000';
  end if;
  perform 1 from atum_private.company_s2_host_capacities
    where computer=a.target_computer and incarnation=a.target_incarnation for update;
  perform 1 from atum_private.agent_runtime where owner=p_company and agent=p_agent
    and computer=a.target_computer and incarnation=a.target_incarnation and image=a.target_image
    and home_root=a.target_home_root and credential_binding=a.target_credential_binding for update;
  if not found then raise exception 'company_adoption_blocked' using detail='placement_changed'; end if;
  perform 1 from atum_private.company_funding_policy where company=p_company and enabled
    and task_limit>0 and company_daily_limit_micro_protons>0 and requester_daily_limit_micro_protons>0 for share;
  if not found or exists (select from atum_private.hermes_payer_stops where payer=p_company) then
    raise exception 'company_adoption_blocked' using detail='funding_unavailable';
  end if;
  perform 1 from atum_private.company_ai_agents where company=p_company and agent=p_agent
    and executor=a.executor and enabled and state='ready' for share;
  if not found then raise exception 'company_adoption_blocked' using detail='agent_not_ready'; end if;
  perform 1 from atum.principals where id=p_company and kind='organization' and state='active' for share;
  if not found then raise exception 'company_adoption_blocked' using detail='company_unavailable'; end if;
  perform 1 from atum.principals where id=p_agent and kind='agent' and state='active' for share;
  if not found then raise exception 'company_adoption_blocked' using detail='agent_unavailable'; end if;
  -- Re-verify policy, default room, rate-limit receipt, and host capacity right before switch.
  if exists (select from atum_private.company_private_cos_identity_jobs j
      join atum_private.agent_runtime rt on rt.agent=j.agent
      where j.company=p_company and not atum_private.company_s2_rollout_held(p_company,j.member)
        and (rt.state='moving' or (rt.runtime='hermes' and rt.desired<>'stopped'))) then
    raise exception 'company_adoption_blocked' using detail='legacy_pair_runtime_active';
  end if;
  if not exists (
    select 1 from atum_private.company_s2_policy sp
    where sp.company = p_company and sp.shared
      and sp.model_alias = a.model_alias
      and sp.model_alias = atum_private.company_s2_model_alias(p_company) for share
  ) then
    raise exception 'company_adoption_blocked' using errcode = '55000', detail = 's2_policy_not_enabled';
  end if;

  if not exists (
    select 1 from atum_private.company_channels ch
    join atum_private.company_channel_rooms cr on cr.company = ch.company and cr.channel = ch.id
    where ch.company = p_company and ch.id = a.default_channel and cr.room = a.default_room
      and ch.system_key = 'default' and ch.state = 'active' and ch.visibility = 'public'
  ) then
    raise exception 'company_adoption_blocked' using errcode = '55000', detail = 'default_room_missing';
  end if;

  if not atum_private.agent_ratelimit_verified(p_agent) then
    raise exception 'runtime_ratelimit_pending' using errcode = '55000';
  end if;

  v_cap := atum_private.company_s2_host_capacity_status(a.target_computer, a.target_incarnation, p_agent);
  if (v_cap->>'available')::boolean is not true then
    raise exception 'company_adoption_blocked' using errcode = '55000', detail = 'host_capacity_exhausted';
  end if;

  if (a.inventory->>'reuseServing')::boolean then
    -- Admit rooms on the existing 0655 runtime. No second move, MAS call,
    -- new session, or history import. Only the original verified fence replays.
    perform atum_private.company_s2_binding(p_agent,true);
    perform atum_private.company_cutover_quiescent(p_agent,false,null);
    if cardinality(atum_private.company_s2_adoption_blockers(
        p_company,p_agent,a.executor,a.mode,a.target_computer,a.target_incarnation,a.model_alias))>0
      or not exists (select from atum_private.agent_runtime rt
        join atum_private.company_runtime_cutovers cc on cc.agent=rt.agent
        where rt.agent=p_agent and cc.partition_room=a.default_room and cc.partition_channel=a.default_channel
          and rt.manifest->'fence'=p_fence and cc.state='serving' for share of cc)
    then raise exception 'company_adoption_blocked' using detail='serving_proof_changed'; end if;
  elsif a.mode = 'fresh' then
    select * into strict r from atum_private.agent_runtime where owner = p_company and agent = p_agent for update;
    if r.state <> 'moving' or r.target_runtime is distinct from 'hermes' then
      raise exception 'company_adoption_state_invalid' using errcode = '55000', detail = 'runtime_not_moving';
    end if;
    if atum_private.company_s2_adoption_detect_mode(p_company,p_agent)<>'fresh' then
      raise exception 'company_adoption_blocked' using detail='fresh_proof_changed';
    end if;
    perform atum_private.company_cutover_quiescent(p_agent,false,null);
    -- Reuse M0532 fresh finish (enforces empty-history, freshHomeVerified, legacyHomeEmptyVerified,
    -- oldMasSessionRevokeReadbackVerified, evidenceId, drained, stopped, credentialsRevoked, storageFenced).
    perform atum.company_runtime_fresh_finish(p_company, p_agent, r.generation, r.handover, p_fence);

    -- Establish S2 partition and `serving` cutover record atomically inside this same transaction.
    v_retained := atum_private.company_cutover_retained(p_agent);
    insert into atum_private.company_runtime_cutovers(
      agent, company, kind, executor, state, partition_channel, partition_room,
      inventory, retained_digest, history
    ) values (
      p_agent, p_company, 'company', a.executor, 'serving', a.default_channel, a.default_room,
      jsonb_build_object(
        'placementMode', 'fresh',
        'evidenceId', p_fence->>'evidenceId',
        'retained', v_retained->'counts',
        'adoptedAt', v_now
      ),
      v_retained->>'digest',
      jsonb_build_array(jsonb_build_object('step', 'fresh_adoption_switch', 'to', 'serving', 'at', v_now))
    )
    on conflict (agent) do update set
      state = 'serving',
      partition_channel = excluded.partition_channel,
      partition_room = excluded.partition_room,
      inventory = excluded.inventory,
      retained_digest = excluded.retained_digest,
      updated_at = v_now,
      history = atum_private.company_runtime_cutovers.history || excluded.history
    where company_runtime_cutovers.company=p_company and company_runtime_cutovers.kind='company'
      and company_runtime_cutovers.executor=a.executor and company_runtime_cutovers.state='planned';
    if not found then raise exception 'company_adoption_state_invalid'; end if;

    perform atum_private.company_s2_membership_rewrite(p_company, p_agent);

    -- Suppress pending legacy channel welcome on fresh adoption (never fabricate `published`).
    update atum_private.company_onboarding_welcomes
      set state = 'suppressed'
      where company = p_company and agent = p_agent and state = 'pending';
  else
    select * into c from atum_private.company_runtime_cutovers where agent = p_agent for update;
    if not found or c.state <> 'session_revoked' then
      raise exception 'company_adoption_state_invalid' using errcode = '55000', detail = coalesce(c.state, 'cutover_missing');
    end if;
    -- Reuse M0655 retained finish (enforces legacyHomeFencedVerified, retainedDigest, MAS readback).
    perform atum.company_runtime_cutover_finish(p_company, p_agent, p_fence);
  end if;

  -- Verify default channel row exists in 0672's company_agent_rooms.
  v_ch_room_id := atum_private.company_agent_room_seed_default(p_company, p_agent);
  if v_ch_room_id is null then
    raise exception 'company_adoption_blocked' using errcode = '55000', detail = 'default_room_seed_failed';
  end if;

  -- Mint fresh DM incarnations for every active non-held member (isolated from any legacy pair).
  insert into atum_private.company_agent_room_incarnations(company, member, admission_epoch)
  select cm.company, cm.member, cm.admission_epoch
  from atum_private.company_memberships cm
  join atum.principals h on h.id = cm.member and h.kind = 'human' and h.state = 'active'
  where cm.company = p_company and cm.state = 'active' and cm.admission_epoch > 0
    and not atum_private.company_s2_rollout_held(p_company, cm.member)
  on conflict (company, member, admission_epoch) do nothing;

  -- Flip single-authority manifest admission ONCE.
  insert into atum_private.company_agent_room_manifests(agent, company, admitted_at, manifest_revision, updated_at)
    values (p_agent, p_company, v_now, 1, v_now)
  on conflict (agent) do update
    set admitted_at = coalesce(atum_private.company_agent_room_manifests.admitted_at, v_now),
        manifest_revision = atum_private.company_agent_room_manifests.manifest_revision + 1,
        updated_at = v_now;

  -- Retire all existing non-held legacy private CoS pairs cleanly with receipts.
  for v_pair in
    select p.membership_incarnation
    from atum_private.company_private_cos_pairs p
    where p.company = p_company and p.state in ('uncreated', 'preparing', 'ready')
      and not atum_private.company_s2_rollout_held(p_company, p.member)
    order by p.created_at, p.membership_incarnation
  loop
    v_total := v_total + 1;
    perform atum_private.company_s2_retire_one_pair(v_pair.membership_incarnation, p_agent);
    v_retired := v_retired + 1;
  end loop;

  update atum_private.company_s2_adoptions
    set state = 'adopted',
        switched_at = v_now,
        fence_evidence = p_fence,
        legacy_pairs_total = greatest(legacy_pairs_total, v_total),
        legacy_pairs_retired = v_retired,
        updated_at = v_now,
        history = atum_private.company_s2_adoption_append_history(
          history, 'commit_switch', state, 'adopted', p_fence->>'evidenceId'
        )
    where company = p_company and agent = p_agent
    returning * into a;

  return atum_private.company_s2_adoption_view(a);
end $$;

-- Before switch ONLY: abort safely and lift freeze without leaving two writers.
-- After switch: REFUSED (`company_adoption_already_switched`); use fence_repair instead!
create function atum.company_s2_adoption_abort(
  p_company uuid, p_agent uuid, p_reason text, p_evidence jsonb default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.company_s2_adoptions;
  r atum_private.agent_runtime;
  c atum_private.company_runtime_cutovers;
begin
  if p_company is null or p_agent is null or coalesce(length(btrim(p_reason)), 0) not between 1 and 200 then
    raise exception 'matrix_invalid';
  end if;

  perform 1 from atum_private.company_workspaces where principal = p_company for update;
  if not found then raise exception 'matrix_denied'; end if;
  if atum_private.company_s2_rollout_held(p_company, null) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.answering:' || p_agent::text, 0));
  if not atum_private.agent_runtime_owner_serial(p_company) then raise exception 'matrix_denied'; end if;

  select * into a from atum_private.company_s2_adoptions where company = p_company and agent = p_agent for update;
  if not found then raise exception 'company_adoption_not_planned' using errcode = '55000'; end if;
  if a.state = 'aborted' then
    return atum_private.company_s2_adoption_view(a);
  end if;
  if a.switched_at is not null or a.state in ('adopted', 'repair_required') then
    raise exception 'company_adoption_already_switched' using errcode = '55000', detail = 'fence_and_repair_forward';
  end if;

  if a.state='planned' or (a.inventory->>'reuseServing')::boolean then
    -- Planning or reusing an existing partition owns no runtime or predecessor cutover to reverse.
    null;
  elsif exists (select from atum_private.company_runtime_cutovers where agent=p_agent and state='serving')
    or exists (select from atum_private.agent_runtime where agent=p_agent and runtime='hermes') then
    raise exception 'company_adoption_already_switched' using errcode='55000';
  elsif a.mode = 'retained' then
    select * into c from atum_private.company_runtime_cutovers where agent = p_agent;
    if found and c.state <> 'serving' then
      perform atum.company_runtime_cutover_abort(p_company, p_agent, p_evidence);
    end if;
  else
    select * into r from atum_private.agent_runtime where owner = p_company and agent = p_agent for update;
    if found and r.state = 'moving' then
      perform atum.agent_runtime_abort(p_company, p_agent, r.generation, r.handover);
    elsif found and r.runtime = 'controller' then
      update atum_private.agent_runtime set desired = 'running', updated_at = clock_timestamp() where agent = p_agent;
    end if;
  end if;

  update atum_private.company_s2_adoptions
    set state = 'aborted',
        default_channel = null,
        default_room = null,
        aborted_at = clock_timestamp(),
        abort_reason = btrim(p_reason),
        updated_at = clock_timestamp(),
        history = atum_private.company_s2_adoption_append_history(
          history, 'abort', state, 'aborted', btrim(p_reason)
        )
    where company = p_company and agent = p_agent
    returning * into a;

  return atum_private.company_s2_adoption_view(a);
end $$;

-- After switch ONLY: fence S2 runtime and repair forward without ever reverting to legacy writers.
create function atum.company_s2_adoption_fence_repair(
  p_company uuid, p_agent uuid, p_action text, p_reason text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.company_s2_adoptions;
  v_cap jsonb;
begin
  if p_company is null or p_agent is null
    or coalesce(p_action, '') not in ('fence', 'resume')
    or coalesce(length(btrim(p_reason)), 0) not between 1 and 200
  then
    raise exception 'matrix_invalid';
  end if;

  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  if atum_private.company_s2_rollout_held(p_company, null) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.answering:' || p_agent::text, 0));
  if not atum_private.agent_runtime_owner_serial(p_company) then raise exception 'matrix_denied'; end if;

  select * into a from atum_private.company_s2_adoptions where company = p_company and agent = p_agent for update;
  if not found or a.switched_at is null or a.state not in ('adopted', 'repair_required') then
    raise exception 'company_adoption_state_invalid' using errcode = '55000', detail = coalesce(a.state, 'unplanned');
  end if;

  if p_action = 'fence' then
    perform atum_private.company_turns_close(null, p_agent, null, 'adoption_repair_fenced');
    update atum_private.agent_runtime
      set desired = 'stopped', updated_at = clock_timestamp()
      where owner = p_company and agent = p_agent and runtime = 'hermes';
    update atum_private.company_s2_adoptions
      set state = 'repair_required',
          repair_reason = btrim(p_reason),
          updated_at = clock_timestamp(),
          history = atum_private.company_s2_adoption_append_history(
            history, 'fence', state, 'repair_required', btrim(p_reason)
          )
      where company = p_company and agent = p_agent
      returning * into a;
  else
    if a.state <> 'repair_required' then
      raise exception 'company_adoption_state_invalid' using errcode = '55000', detail = a.state;
    end if;
    if not atum_private.company_s2_cutover_serving(p_agent)
      or not exists (select 1 from atum_private.company_s2_policy sp where sp.company = p_company and sp.shared)
      or not exists (select 1 from atum_private.company_agent_room_manifests mf where mf.agent = p_agent and mf.admitted_at is not null)
      or not atum_private.agent_ratelimit_verified(p_agent)
    then
      raise exception 'company_adoption_blocked' using errcode = '55000', detail = 'repair_preconditions_unmet';
    end if;
    perform 1 from atum_private.company_s2_host_capacities
      where computer=a.target_computer and incarnation=a.target_incarnation for update;
    v_cap := atum_private.company_s2_host_capacity_status(a.target_computer, a.target_incarnation, p_agent);
    if (v_cap->>'available')::boolean is not true then
      raise exception 'company_adoption_blocked' using errcode = '55000', detail = 'host_capacity_exhausted';
    end if;
    update atum_private.agent_runtime
      set desired = 'running', updated_at = clock_timestamp()
      where owner = p_company and agent = p_agent and runtime = 'hermes';
    update atum_private.company_s2_adoptions
      set state = 'adopted',
          repair_reason = null,
          updated_at = clock_timestamp(),
          history = atum_private.company_s2_adoption_append_history(
            history, 'resume', state, 'adopted', btrim(p_reason)
          )
      where company = p_company and agent = p_agent
      returning * into a;
  end if;

  return atum_private.company_s2_adoption_view(a);
end $$;

-- Idempotent forward-repair & receipt synchronization for legacy pair retirements.
create function atum.company_s2_adoption_retire_pairs(p_company uuid, p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.company_s2_adoptions;
  v_pair record;
  v_receipts jsonb;
  v_total integer;
  v_pending integer;
  v_complete integer;
begin
  if p_company is null or p_agent is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum_private.company_workspaces where principal = p_company for share;
  if not found then raise exception 'matrix_denied'; end if;
  if atum_private.company_s2_rollout_held(p_company, null) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;

  select * into a from atum_private.company_s2_adoptions where company = p_company and agent = p_agent for update;
  if not found or a.switched_at is null or a.state not in ('adopted', 'repair_required') then
    raise exception 'company_adoption_state_invalid' using errcode = '55000', detail = coalesce(a.state, 'unplanned');
  end if;

  for v_pair in
    select p.membership_incarnation
    from atum_private.company_private_cos_pairs p
    where p.company = p_company and p.state in ('uncreated', 'preparing', 'ready')
      and not atum_private.company_s2_rollout_held(p_company, p.member)
    order by p.created_at, p.membership_incarnation
  loop
    perform atum_private.company_s2_retire_one_pair(v_pair.membership_incarnation, p_agent);
  end loop;

  -- Synchronize completed teardowns from company_private_cos_identity_jobs into retirement receipts.
  update atum_private.company_s2_adoption_pair_retirements ar
    set teardown_state = j.teardown_state,
        teardown_at = j.teardown_at,
        receipt = ar.receipt || jsonb_build_object('teardownState', j.teardown_state, 'teardownAt', j.teardown_at),
        updated_at = clock_timestamp()
    from atum_private.company_private_cos_identity_jobs j
    where ar.company = p_company and ar.agent = p_agent
      and j.membership_incarnation = ar.membership_incarnation
      and (ar.teardown_state is distinct from j.teardown_state or ar.teardown_at is distinct from j.teardown_at);

  select
    count(*)::integer,
    count(*) filter (where ar.teardown_state in ('pending', 'revoking'))::integer,
    count(*) filter (where ar.teardown_state in ('complete', 'not_required'))::integer,
    coalesce(jsonb_agg(ar.receipt order by ar.retired_at, ar.membership_incarnation), '[]'::jsonb)
  into v_total, v_pending, v_complete, v_receipts
  from atum_private.company_s2_adoption_pair_retirements ar
  where ar.company = p_company and ar.agent = p_agent;

  update atum_private.company_s2_adoptions
    set legacy_pairs_total = greatest(legacy_pairs_total, v_total),
        legacy_pairs_retired = v_total,
        updated_at = clock_timestamp()
    where company = p_company and agent = p_agent;

  return jsonb_build_object(
    'schemaVersion', 1,
    'companyId', p_company,
    'agentPrincipal', p_agent,
    'total', v_total,
    'teardownPending', v_pending,
    'teardownComplete', v_complete,
    'receipts', v_receipts
  );
end $$;

-- Shell calls only this closed dispatcher. A credential for another controller,
-- or an assignment which changed since the previous step, confers no authority.
-- Global capacity is operator configuration and is never a controller operation.
create function atum.company_s2_adoption_controller(
  p_controller uuid, p_credential_digest text, p_operation text, p_args jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_company uuid := (p_args->>'p_company')::uuid;
  v_agent uuid := (p_args->>'p_agent')::uuid;
  v_input jsonb;
begin
  perform atum.company_s2_adoption_controller_verify(p_controller,p_credential_digest);
  perform 1 from atum_private.company_workspaces where principal=v_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.cloud_controllers c
    join atum_private.cloud_controller_credentials k on k.controller=c.id and k.retired_at is null
    join atum_private.company_ai_identity_jobs j on j.company=v_company and j.controller=c.id
    join atum_private.company_ai_agents ai on ai.company=j.company and ai.agent=j.agent and ai.executor=j.executor
    join atum_private.cloud_enrollments e on e.controller=c.id and e.owner=j.company
      and e.agent=j.agent and e.executor=j.executor and e.kind='company_ai'
    where c.id=p_controller and c.active and c.retired_at is null
      and j.state='bound'
      and ((e.state='active' and e.trust='trusted') or exists (
        select from atum_private.company_runtime_cutovers cc where cc.company=j.company
          and cc.agent=j.agent and cc.executor=j.executor and cc.kind='company'
          and cc.state in ('session_revoking','session_revoked','serving','aborted_recovery_needed','aborted_recovery_blocked')))
      and atum_private.cloud_digest_equal(k.digest,p_credential_digest)
      and (j.agent=v_agent or (v_agent is null and p_operation in ('company_s2_adoption_status','company_s2_adoption_funding_initialize')))
    for share of c,k,j,e;
  if not found then raise exception 'matrix_denied'; end if;
  if atum_private.company_s2_rollout_held(v_company,null) then
    raise exception 'company_rollout_held' using errcode='55000';
  end if;
  case p_operation
    when 'company_s2_adoption_status' then return atum.company_s2_adoption_status(v_company,v_agent);
    when 'company_s2_adoption_funding_initialize' then return atum.company_s2_adoption_funding_initialize(v_company);
    when 'company_s2_adoption_plan' then
      v_input := p_args->'p_input';
      if v_input ? 'startedBy' then raise exception 'matrix_invalid'; end if;
      return atum.company_s2_adoption_plan(v_company,v_agent,v_input ||
        jsonb_build_object('startedBy','controller:' || p_controller::text));
    when 'company_s2_adoption_freeze' then return atum.company_s2_adoption_freeze(v_company,v_agent);
    when 'company_s2_adoption_drain' then return atum.company_s2_adoption_drain(v_company,v_agent);
    when 'company_s2_adoption_begin_switch' then return atum.company_s2_adoption_begin_switch(v_company,v_agent);
    when 'company_runtime_cutover_legacy_revoking','company_runtime_cutover_legacy_revoked' then
      if not exists (select from atum_private.company_s2_adoptions where company=v_company and agent=v_agent
          and mode='retained' and state='switching') then
        raise exception 'company_adoption_state_invalid' using errcode='55000';
      end if;
      if p_operation='company_runtime_cutover_legacy_revoking' then
        return atum.company_runtime_cutover_legacy_revoking(v_company,v_agent);
      end if;
      return atum.company_runtime_cutover_legacy_revoked(v_company,v_agent,p_args->'p_evidence');
    when 'company_s2_adoption_commit_switch' then
      return atum.company_s2_adoption_commit_switch(v_company,v_agent,p_args->'p_fence');
    when 'company_s2_adoption_abort' then
      return atum.company_s2_adoption_abort(v_company,v_agent,p_args->>'p_reason');
    when 'company_s2_adoption_fence_repair' then
      return atum.company_s2_adoption_fence_repair(v_company,v_agent,p_args->>'p_action',p_args->>'p_reason');
    when 'company_s2_adoption_retire_pairs' then return atum.company_s2_adoption_retire_pairs(v_company,v_agent);
    else raise exception 'matrix_invalid';
  end case;
end $$;

-- ── 7. Grants & Predecessor Ledger Finalization ──────────────────────────────────────────────
do $grants$
declare f record;
begin
  for f in
    select p.oid::regprocedure::text as sig, n.nspname, p.proname
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where p.oid in (
      'atum_private.company_s2_rollout_held(uuid,uuid)'::regprocedure,
      'atum_private.company_s2_company_adopted(uuid)'::regprocedure,
      'atum_private.company_s2_legacy_frozen(uuid)'::regprocedure,
      'atum_private.company_s2_legacy_member_frozen(uuid,uuid)'::regprocedure,
      'atum_private.company_s2_host_capacity_status(uuid,uuid,uuid)'::regprocedure,
      'atum_private.company_funding_policy_initialize(uuid,boolean)'::regprocedure,
      'atum_private.company_funding_policy_on_workspace_create()'::regprocedure,
      'atum_private.company_s2_retire_one_pair(uuid,uuid)'::regprocedure,
      'atum_private.company_s2_adoption_profile_cleanup()'::regprocedure,
      'atum_private.company_s2_adoption_hold_guard()'::regprocedure,
      'atum_private.company_s2_adoption_freeze_guard()'::regprocedure,
      'atum_private.company_s2_adoption_detect_mode(uuid,uuid)'::regprocedure,
      'atum_private.company_s2_adoption_blockers(uuid,uuid,uuid,text,uuid,uuid,text)'::regprocedure,
      'atum_private.company_s2_adoption_drain_blockers(uuid,uuid)'::regprocedure,
      'atum_private.company_s2_adoption_view(atum_private.company_s2_adoptions)'::regprocedure,
      'atum_private.company_s2_adoption_append_history(jsonb,text,text,text,text)'::regprocedure,
      'atum.company_s2_adoption_controller(uuid,text,text,jsonb)'::regprocedure,
      'atum.company_s2_adoption_controller_verify(uuid,text)'::regprocedure,
      'atum.company_s2_host_capacity_set(uuid,uuid,integer)'::regprocedure,
      'atum.company_s2_adoption_funding_initialize(uuid)'::regprocedure,
      'atum.company_s2_adoption_status(uuid,uuid)'::regprocedure,
      'atum.company_s2_adoption_plan(uuid,uuid,jsonb)'::regprocedure,
      'atum.company_s2_adoption_freeze(uuid,uuid)'::regprocedure,
      'atum.company_s2_adoption_drain(uuid,uuid)'::regprocedure,
      'atum.company_s2_adoption_begin_switch(uuid,uuid)'::regprocedure,
      'atum.company_s2_adoption_commit_switch(uuid,uuid,jsonb)'::regprocedure,
      'atum.company_s2_adoption_abort(uuid,uuid,text,jsonb)'::regprocedure,
      'atum.company_s2_adoption_fence_repair(uuid,uuid,text,text)'::regprocedure,
      'atum.company_s2_adoption_retire_pairs(uuid,uuid)'::regprocedure
    )
      or p.oid in (select copy_signature::regprocedure from atum_private.company_s2_adoption_predecessors)
  loop
    execute 'revoke all on function ' || f.sig || ' from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress';
    if exists (select 1 from pg_roles where rolname = 'ledger_operator') then
      execute 'revoke all on function ' || f.sig || ' from ledger_operator';
    end if;
    if f.nspname = 'atum' and f.proname not like '%\_pre\_0673' then
      execute 'grant execute on function ' || f.sig || ' to service_role';
    end if;
  end loop;
  -- CREATE OR REPLACE preserves the original ACLs, including ledger_operator.
end $grants$;

update atum_private.company_s2_adoption_predecessors p
  set installed_md5 = (select md5(pr.prosrc) from pg_proc pr where pr.oid = p.signature::regprocedure);

do $verify$
begin
  if (select count(*) from atum_private.company_s2_adoption_predecessors) <> 15
    or exists (select 1 from atum_private.company_s2_adoption_predecessors where installed_md5 is null or installed_md5 = body_md5) then
    raise exception '0673 predecessor ledger incomplete (count=%)',
      (select count(*) from atum_private.company_s2_adoption_predecessors);
  end if;
end $verify$;

drop function pg_temp.s2a_capture(text, text);

notify pgrst, 'reload schema';
commit;
