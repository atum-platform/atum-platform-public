-- REQ-TEAMSPACE-UNIFIED-S2-RUNTIME-01 · Wave U1 · Lane S (migration 0655, the plan's `06XX-A`).
-- Plan Rev 4: §4 (placement, partitions, credentials, turn contract, projection, health), §6 (company-wallet-only
-- inference), §7 (cutover, legacy split, rollback). Frozen pack: spec/company-turn/v2 (atum.company-turn/2).
--
-- Everything here is default OFF. With no row in atum_private.company_s2_policy and none in
-- atum_private.company_runtime_cutovers, every wrapped or amended function returns its predecessor's answer:
--   * wraps delegate to a byte-identical `_pre_0655` copy of the predecessor;
--   * injected predicates are true for every agent without a cutover row.
-- Each predecessor is pinned on the MD5 of its body (held and full history agree on all fourteen) and its exact
-- definition is stored in atum_private.company_s2_predecessors for the paired rollback.
--
-- Standing rule 1: every new table lives in atum_private, has RLS enabled and no client grant. Server-owned
-- columns are written only by the security-definer functions below; no anon or authenticated grant exists.
--
-- 0564 and 0598 stay replayable: none of 0564's six pinned functions nor 0598's one is created, replaced or
-- renamed here. The receipt column 0564 adds is forward-ported with the identical definition (`if not exists`).
--
-- Rollback: supabase/rollbacks/0655_unified_s2_company_runtime_u1.down.sql (refuses while any cutover row is
-- `prepared` or later, or any turn is unsettled; otherwise restores every predecessor byte for byte).
begin;
set local lock_timeout = '5s';

-- ── 0. Guards ────────────────────────────────────────────────────────────────────────────────────────────────
do $guard$
begin
  if to_regclass('atum_private.company_runtime_cutovers') is not null
    or to_regclass('atum_private.company_s2_predecessors') is not null then
    raise exception '0655 is already applied';
  end if;
  if to_regclass('atum_private.company_bot_profiles') is null
    or to_regclass('atum_private.company_work_runs') is null
    or to_regclass('atum_private.s2_company_turn_receipts') is null
    or to_regprocedure('atum_private.company_daily_budget_available(uuid,uuid,bigint)') is null
    or to_regprocedure('atum.s2_company_turn(text,text,text,jsonb,text)') is null then
    raise exception '0655 requires 0527, 0533, 0646 and 0648';
  end if;
end $guard$;

-- ── 1. Predecessor ledger ────────────────────────────────────────────────────────────────────────────────────
create table atum_private.company_s2_predecessors (
  signature text primary key,
  mode text not null check (mode in ('wrap', 'inject')),
  copy_signature text,
  ddl text not null,
  body_md5 text not null check (body_md5 ~ '^[0-9a-f]{32}$'),
  installed_md5 text check (installed_md5 ~ '^[0-9a-f]{32}$'),
  captured_at timestamptz not null default clock_timestamp(),
  check ((mode = 'wrap') = (copy_signature is not null))
);

-- Session-local migration helpers (dropped before commit). `capture` pins the body, stores its definition and,
-- for a wrap, installs the byte-identical `_pre_0655` copy that the wrapper delegates to.
create function pg_temp.s2_capture(p_signature text, p_mode text, p_accepted text[]) returns text
language plpgsql as $$
declare
  v_oid oid := to_regprocedure(p_signature);
  v_ddl text; v_md5 text; v_name text := split_part(p_signature, '(', 1);
  v_head text; v_copy text; v_at integer;
begin
  if v_oid is null then raise exception '0655 predecessor missing: %', p_signature; end if;
  select md5(prosrc) into v_md5 from pg_proc where oid = v_oid;
  if v_md5 is null or not (v_md5 = any (p_accepted)) then
    raise exception '0655 predecessor drift: % has body %', p_signature, v_md5;
  end if;
  v_ddl := pg_get_functiondef(v_oid);
  if p_mode = 'wrap' then
    v_head := 'FUNCTION ' || v_name || '(';
    v_at := position(v_head in v_ddl);
    v_copy := v_name || '_pre_0655(' || substr(p_signature, length(v_name) + 2);
    if v_at = 0 or to_regprocedure(v_copy) is not null then
      raise exception '0655 predecessor copy refused: %', p_signature;
    end if;
    execute overlay(v_ddl placing 'FUNCTION ' || v_name || '_pre_0655(' from v_at for length(v_head));
    execute 'revoke all on function ' || v_copy || ' from public, anon, authenticated, service_role';
    if (select md5(prosrc) from pg_proc where oid = to_regprocedure(v_copy)) is distinct from v_md5 then
      raise exception '0655 predecessor copy differs: %', p_signature;
    end if;
  end if;
  insert into atum_private.company_s2_predecessors(signature, mode, copy_signature, ddl, body_md5)
    values (p_signature, p_mode, v_copy, v_ddl, v_md5);
  return v_ddl;
end $$;

create function pg_temp.s2_wrap(p_signature text, p_accepted text[]) returns void
language plpgsql as $$
begin
  perform pg_temp.s2_capture(p_signature, 'wrap', p_accepted);
end $$;

-- `inject` replaces exactly one occurrence of a marker in the pinned predecessor; anything else is drift.
create function pg_temp.s2_inject(p_signature text, p_accepted text[], p_marker text, p_replacement text) returns void
language plpgsql as $$
declare v_ddl text := pg_temp.s2_capture(p_signature, 'inject', p_accepted);
begin
  if cardinality(string_to_array(v_ddl, p_marker)) is distinct from 2 then
    raise exception '0655 injection anchor drift: %', p_signature;
  end if;
  execute replace(v_ddl, p_marker, p_replacement);
end $$;

-- ── 2. Cohort policy (L11): default OFF, operator-written, one row per company ───────────────────────────────
-- v1 allows exactly one priced pair; the saved definition is never rewritten (§4.4).
create table atum_private.company_s2_model_aliases (
  alias text primary key references atum_private.matrix_model_catalog(alias),
  provider_model text not null unique
);
insert into atum_private.company_s2_model_aliases(alias, provider_model)
  select c.alias, c.provider_model from atum_private.matrix_model_catalog c
  where c.alias = 'nguyet-thuc' and c.provider_model = 'openai/gpt-6-luna';

-- G1 (creation-path forward-port, U3a) and B0 (brain read approval, U3b) record their marker here.
create table atum_private.company_s2_markers (
  marker text primary key check (marker in ('g1', 'b0')),
  recorded_at timestamptz not null default clock_timestamp()
);

create table atum_private.company_s2_policy (
  company uuid primary key references atum_private.company_workspaces(principal) on delete restrict,
  shared boolean not null default false,
  pairs boolean not null default false,
  brain boolean not null default false,
  fleet boolean not null default false check (not fleet),
  model_alias text not null references atum_private.company_s2_model_aliases(alias),
  retention text not null default 'undecided' check (retention in ('undecided', 'retain_in_place')),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp()
);

-- Expected host-authority plugin revision for cohort containers (§4.7). No row means no report is current.
create table atum_private.company_s2_release (
  singleton boolean primary key default true check (singleton),
  plugin_revision text not null check (length(plugin_revision) between 1 and 200),
  updated_at timestamptz not null default clock_timestamp()
);

-- ── 3. Cutover record: one row per agent, the persisted fact ─────────────────────────────────────────────────
create table atum_private.company_runtime_cutovers (
  agent uuid primary key references atum.principals(id) on delete restrict,
  company uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  kind text not null check (kind in ('company', 'member')),
  executor uuid not null,
  member uuid,
  membership_incarnation uuid,
  state text not null default 'planned' check (state in ('planned', 'prepared', 'quiesced', 'begun',
    'session_revoking', 'session_revoked', 'serving', 'aborted_recovery_needed', 'aborted_recovery_blocked')),
  partition_channel uuid,
  partition_room text check (partition_room is null or partition_room ~ '^![^[:space:]]+$'),
  inventory jsonb not null,
  retained_digest text not null check (retained_digest ~ '^[0-9a-f]{64}$'),
  legacy_session_id text,
  legacy_operation uuid,
  blocked_reason text,
  context_epoch bigint not null default 0 check (context_epoch between 0 and 9007199254740991),
  restart_pending_at timestamptz,
  history jsonb not null default '[]'::jsonb,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  check ((kind = 'member') = (member is not null and membership_incarnation is not null)),
  check ((kind = 'company') = (partition_channel is not null) or partition_room is null),
  check ((state in ('prepared', 'quiesced', 'begun', 'session_revoking', 'session_revoked', 'serving'))
    = (partition_room is not null)),
  check (state not in ('session_revoking', 'session_revoked')
    or (legacy_session_id is not null and legacy_operation is not null)),
  check ((state = 'aborted_recovery_blocked') = (blocked_reason is not null))
);
create index company_runtime_cutovers_company on atum_private.company_runtime_cutovers(company);

-- ── 4. Matrix session ledger: every company-branch session Shell creates is accounted for (§4.4) ─────────────
create table atum_private.company_s2_matrix_sessions (
  id uuid primary key default gen_random_uuid(),
  agent uuid not null references atum.principals(id) on delete restrict,
  company uuid not null,
  device_id text not null check (device_id ~ '^ATUM_HERMES_[0-9a-f]{32}$'),
  mas_session_id text check (mas_session_id is null or mas_session_id ~ '^[A-Za-z0-9]{1,255}$'),
  state text not null default 'issuing' check (state in ('issuing', 'live', 'revoking', 'revoked')),
  generation bigint not null,
  computer uuid not null,
  incarnation uuid not null,
  expires_at timestamptz,
  issued_at timestamptz,
  revoked_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  check ((state = 'issuing') = (mas_session_id is null)),
  check ((state = 'revoked') = (revoked_at is not null))
);
create unique index company_s2_matrix_sessions_session
  on atum_private.company_s2_matrix_sessions(agent, mas_session_id) where mas_session_id is not null;
-- A pull never leaves two live sessions, nor two issues in flight, for one agent.
create unique index company_s2_matrix_sessions_one_live
  on atum_private.company_s2_matrix_sessions(agent) where state = 'live';
create unique index company_s2_matrix_sessions_one_issuing
  on atum_private.company_s2_matrix_sessions(agent) where state = 'issuing';

-- ── 5. Health report: written only by the host-credential RPC (§4.7) ─────────────────────────────────────────
create table atum_private.company_s2_health (
  agent uuid primary key references atum.principals(id) on delete restrict,
  generation bigint not null,
  computer uuid not null,
  incarnation uuid not null,
  healthy boolean not null,
  plugin_revision text not null,
  image_label boolean not null,
  joined_rooms text[] not null,
  pending_invites text[] not null,
  container_started_at timestamptz not null,
  reported_at timestamptz not null default clock_timestamp()
);

-- ── 6. Turn tables, cloned from Company Work (0646:373-419) with the publication facts of §4.5 ───────────────
-- One row per (agent, room, event), admitted or refused. A refused event has no hold, no reservation and no
-- spending state. The capability digest is supplied at reserve and never rotated.
create table atum_private.company_turns (
  id uuid primary key default gen_random_uuid(),
  company uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  room text not null check (length(room) between 3 and 512 and room ~ '^![^[:space:]]+$'),
  event text not null check (length(event) between 2 and 512 and event ~ '^\$[^[:space:]]+$'),
  audience text not null check (audience in ('company', 'member')),
  member uuid not null,
  proof jsonb not null,
  thread text,
  generation bigint not null,
  computer uuid not null,
  incarnation uuid not null,
  context_epoch bigint not null,
  capability_digest text not null check (capability_digest ~ '^[0-9a-f]{64}$'),
  reserve_state text not null check (reserve_state in ('reserved', 'busy', 'insufficient_funds', 'daily_limit',
    'policy_refused', 'payer_stopped')),
  admitted boolean not null,
  -- Spending (§6.3).
  state text check (state in ('open', 'closing', 'settled')),
  hold uuid references ledger.holds(id),
  funding_reservation uuid references atum_private.company_funding_reservations(id),
  ceiling bigint check (ceiling between 1 and 9007199254740991),
  policy_revision bigint,
  close_reason text,
  opened_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz,
  call_deadline timestamptz,
  charged bigint check (charged >= 0),
  released bigint check (released >= 0),
  settle_key text,
  settle_result jsonb,
  settled_at timestamptz,
  -- Publication (§4.5).
  disposition text not null check (disposition in ('pending', 'reply', 'notice', 'cancelled', 'complete')),
  notice_kind text check (notice_kind in ('busy', 'insufficient_funds', 'daily_limit', 'unavailable', 'interrupted')),
  window_expires_at timestamptz,
  chunk_count integer check (chunk_count between 1 and 256),
  chunk_digests text[] not null default '{}',
  cancel_reason text,
  updated_at timestamptz not null default clock_timestamp(),
  unique (agent, room, event),
  check (admitted = (reserve_state = 'reserved')),
  check (admitted = (state is not null)),
  check (admitted = (hold is not null and funding_reservation is not null and ceiling is not null
    and policy_revision is not null and expires_at is not null)),
  check ((state = 'open') = (state is not null and call_deadline is null)),
  check ((state = 'settled') = (settled_at is not null and charged is not null and released is not null
    and settle_key is not null and settle_result is not null)),
  -- The row shapes of spec/company-turn/v2 `turn.row`.
  check (state is distinct from 'open' or disposition = 'pending'),
  check (admitted or disposition <> 'pending'),
  check (disposition <> 'notice' or notice_kind is not null),
  check (disposition <> 'reply' or notice_kind is null),
  check (notice_kind is null or (admitted and notice_kind = 'interrupted')
    or (not admitted and notice_kind <> 'interrupted')),
  check (admitted or notice_kind is not null),
  check ((disposition in ('reply', 'notice')) = (window_expires_at is not null)),
  check (cardinality(chunk_digests) <= coalesce(chunk_count, 0))
);
create unique index company_turns_capability on atum_private.company_turns(capability_digest);
create unique index company_turns_hold on atum_private.company_turns(hold) where hold is not null;
create unique index company_turns_reservation on atum_private.company_turns(funding_reservation)
  where funding_reservation is not null;
-- One open turn per agent (§6.3). A `closing` turn does not block the next.
create unique index company_turns_one_open on atum_private.company_turns(agent) where state = 'open';
create index company_turns_unsettled on atum_private.company_turns(state, expires_at)
  where state in ('open', 'closing');
create index company_turns_windows on atum_private.company_turns(window_expires_at)
  where disposition in ('reply', 'notice');
create index company_turns_member on atum_private.company_turns(company, member);

create table atum_private.company_turn_calls (
  reservation uuid not null references atum_private.company_turns(id) on delete cascade,
  request_key text not null check (length(request_key) between 1 and 200),
  alias text not null check (length(alias) between 1 and 200),
  ceiling bigint not null check (ceiling between 1 and 9007199254740991),
  charged bigint check (charged >= 0 and charged <= ceiling),
  uncertain boolean not null default false,
  dispatched_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  charged_at timestamptz,
  primary key (reservation, request_key)
);

-- The ten locked notice lines (spec/company-turn/notice-copy.json), by digest only: SHA-256 of the exact NFC
-- UTF-8 line. `check` accepts a notice payload only when its digest is one of the two for the row's kind.
create table atum_private.company_turn_notice_lines (
  payload_digest text primary key check (payload_digest ~ '^[0-9a-f]{64}$'),
  notice_kind text not null check (notice_kind in ('busy', 'insufficient_funds', 'daily_limit', 'unavailable',
    'interrupted')),
  language text not null check (language in ('vi', 'en')),
  unique (notice_kind, language)
);

-- Additive receipt column from held 0564 (identical definition), so Board execution funding has it on a
-- lineage where 0564 never ran. 0564's own `add column if not exists` stays a no-op afterwards.
alter table atum_private.s2_company_turn_receipts
  add column if not exists daily_budget_micro_protons bigint check (daily_budget_micro_protons > 0);

do $rls$
declare t text;
begin
  foreach t in array array['company_s2_predecessors', 'company_s2_model_aliases', 'company_s2_markers',
    'company_s2_policy', 'company_s2_release', 'company_runtime_cutovers', 'company_s2_matrix_sessions',
    'company_s2_health', 'company_turns', 'company_turn_calls', 'company_turn_notice_lines'] loop
    execute format('alter table atum_private.%I enable row level security', t);
    execute format('revoke all on table atum_private.%I from public, anon, authenticated, service_role', t);
  end loop;
end $rls$;

insert into atum_private.company_turn_notice_lines(payload_digest, notice_kind, language) values
  ('e947f35eb01adf1282e7818522bfc8de3293c84af1063df7545e8c89db603fd8', 'busy', 'en'),
  ('6a89b81349fa4ecf426b0e3575abfc0874e4547a2ecb8a021e7d8ecee647453a', 'busy', 'vi'),
  ('a330580553e23008b25bde65ca5b3f151603149b2bb6e9a49440f74677d1649b', 'daily_limit', 'en'),
  ('3b721f9b9bb3633fccaae96503722b4e249ce819a1a701d88730f181fbc08100', 'daily_limit', 'vi'),
  ('657c1fd894e395b039bf758a4f1529e15923333f336ec28d69ebd845c9ef2197', 'insufficient_funds', 'en'),
  ('2b3faee5681df405a236481bd5922dcbb257c854720b1b6141f7365ca7ad6a5f', 'insufficient_funds', 'vi'),
  ('bcdccbdc0cb71ae7462edea9bafae68c35edd4e028eb2bdcf7edb65712902a44', 'interrupted', 'en'),
  ('e744c4be8533795dcbd5c8019ba5c6d6beb865e92cf507208a0269a127bcc3b8', 'interrupted', 'vi'),
  ('645b20a1eac17465f8b17fdc9e40f02cdc89c7aabab17dc41e8e8a69f21d4fcb', 'unavailable', 'en'),
  ('3906dbbcf0e45dcf5ea1f52a8772a1feb8b362a1d0003cb30d861aa85bfe40fe', 'unavailable', 'vi');

-- ── 7. Cohort predicates ─────────────────────────────────────────────────────────────────────────────────────
create function atum_private.company_s2_cutover_serving(p_agent uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select exists (select 1 from atum_private.company_runtime_cutovers c where c.agent = p_agent and c.state = 'serving')
$$;

-- The priced Gateway alias of the company's saved definition, or null when it has no allowed alias (§4.4).
create function atum_private.company_s2_model_alias(p_company uuid) returns text
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select a.alias from atum_private.company_bot_profiles bp
    join atum_private.company_s2_model_aliases a on a.provider_model = bp.definition->>'model_alias'
    join atum_private.matrix_model_catalog c on c.alias = a.alias and c.provider_model = a.provider_model and c.active
    where bp.company = p_company
$$;

-- THE liveness predicate (§4.1), shared by snapshot eligibility (company_runtime_scope) and the live binding
-- (company_host_agent_binding): the cohort switch for this audience class, a cutover record in `serving`, the
-- shared agent's `enabled` flag (so a pause stops pairs too), and no erasure obligation for the agent.
create function atum_private.company_s2_audience_live(p_agent uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select exists (select 1 from atum_private.company_runtime_cutovers c
    join atum_private.company_s2_policy p on p.company = c.company
    join atum_private.company_ai_agents shared on shared.company = c.company
    where c.agent = p_agent and c.state = 'serving'
      and case c.kind when 'company' then p.shared and shared.agent = c.agent else p.pairs end
      and shared.enabled
      and not exists (select 1 from atum_private.company_private_cos_erasure_intents x where x.agent = c.agent)
      and not exists (select 1 from atum_private.agent_home_tombstones t
        where t.owner_principal = c.company and t.agent_principal = c.agent))
$$;

-- True unless the agent holds a partition (cutover `prepared` through `serving`) and the channel is not that
-- partition's channel (§7.3). True for every agent without a cutover row, so each call site is unchanged for a
-- non-cohort company.
create function atum_private.company_s2_partition_admits(p_company uuid, p_agent uuid, p_channel uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select not exists (select 1 from atum_private.company_runtime_cutovers c
    where c.agent = p_agent and c.company = p_company and c.partition_room is not null
      and c.partition_channel is distinct from p_channel)
$$;

-- Policy row guard: 0648's profile table, explicit caps (OD-6), an allowed priced alias, and the G1 / B0 markers.
create function atum_private.company_s2_policy_guard() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  new.updated_at := clock_timestamp();
  -- Switching a class off, or the retention decision, is always allowed: the checks below gate turning
  -- something ON (an insert, a newly enabled class, or a changed model alias), never the way out.
  if tg_op = 'UPDATE' and not (new.shared and not old.shared) and not (new.pairs and not old.pairs)
    and not (new.brain and not old.brain) and new.model_alias is not distinct from old.model_alias
    and new.company = old.company then
    return new;
  end if;
  if to_regclass('atum_private.company_bot_profiles') is null then
    raise exception 'company_s2_policy_refused' using detail = 'profile_table_missing';
  end if;
  if not exists (select 1 from atum_private.company_workspaces w join atum.principals p on p.id = w.principal
      where w.principal = new.company and w.retired_at is null and p.kind = 'organization' and p.state = 'active') then
    raise exception 'company_s2_policy_refused' using detail = 'company_unavailable';
  end if;
  if not exists (select 1 from atum_private.company_funding_policy f where f.company = new.company
      and f.company_daily_limit_micro_protons > 0 and f.requester_daily_limit_micro_protons > 0 and f.task_limit > 0) then
    raise exception 'company_s2_policy_refused' using detail = 'explicit_caps_required';
  end if;
  if atum_private.company_s2_model_alias(new.company) is distinct from new.model_alias then
    raise exception 'company_s2_policy_refused' using detail = 'model_alias_not_allowed';
  end if;
  if new.pairs and not exists (select 1 from atum_private.company_s2_markers where marker = 'g1') then
    raise exception 'company_s2_policy_refused' using detail = 'g1_required';
  end if;
  if new.brain and not exists (select 1 from atum_private.company_s2_markers where marker = 'b0') then
    raise exception 'company_s2_policy_refused' using detail = 'b0_required';
  end if;
  return new;
end $$;
create trigger company_s2_policy_guard before insert or update on atum_private.company_s2_policy
  for each row execute function atum_private.company_s2_policy_guard();

-- ── 8. The cohort binding (§4.1, R2-G) ───────────────────────────────────────────────────────────────────────
-- The predecessor's function with two differences: trust comes from the cutover record (`serving` + the liveness
-- predicate) instead of an `active`/`trusted` enrollment, and the shared agent must be `enabled` and not in
-- `attention` (not `state = 'ready'`). The enrollment row must still exist for this owner, agent and kind, in any
-- state. Membership, epoch, role and pair checks are the predecessor's; the returned keys are the predecessor's.
create function atum_private.company_s2_binding(p_agent uuid, p_require_running boolean) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare r atum_private.agent_runtime; e atum_private.cloud_enrollments; w atum_private.company_workspaces;
  a atum_private.company_ai_agents; pair atum_private.company_private_cos_pairs;
  pb atum_private.company_private_cos_bindings; m atum_private.company_memberships;
  c atum_private.company_runtime_cutovers;
  v_member uuid; v_incarnation uuid; v_revision bigint; v_audience text;
begin
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
  select * into r from atum_private.agent_runtime where agent=p_agent for share;
  if not found or r.runtime<>'hermes' or r.generation<1 or r.computer is null or r.incarnation is null
    or (p_require_running and (r.state<>'active' or r.desired<>'running'))
    or (not p_require_running and r.state not in ('active','moving')) then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.company_runtime_cutovers where agent=p_agent and company=r.owner;
  if not found or c.state<>'serving' or not atum_private.company_s2_audience_live(p_agent) then
    raise exception 'matrix_denied'; end if;
  select * into w from atum_private.company_workspaces where principal=r.owner and retired_at is null for share;
  if not found or not exists(select 1 from atum.principals where id=w.principal and kind='organization' and state='active')
    or not exists(select 1 from atum.principals where id=p_agent and kind='agent' and state='active')
    or not exists(select 1 from atum.matrix_agents where owner=w.principal and principal=p_agent)
    or not exists(select 1 from atum_private.agent_runtime_hosts where computer=r.computer and incarnation=r.incarnation)
    then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where owner=r.owner and agent=r.agent
    and executor=c.executor and kind=case c.kind when 'company' then 'company_ai' else 'company_private_cos' end for share;
  if not found then raise exception 'matrix_denied'; end if;
  if c.kind='company' then
    select * into a from atum_private.company_ai_agents where company=w.principal and agent=p_agent and executor=e.executor for share;
    if not found or not a.enabled or a.state='attention' then raise exception 'matrix_denied'; end if;
    v_member:=w.owner; v_revision:=a.revision; v_audience:='company';
  else
    select * into pb from atum_private.company_private_cos_bindings where company=w.principal and agent=p_agent and executor=e.executor for share;
    if not found or pb.room is distinct from c.partition_room
      or pb.membership_incarnation is distinct from c.membership_incarnation then raise exception 'matrix_denied'; end if;
    select * into pair from atum_private.company_private_cos_pairs where company=pb.company and member=pb.member
      and membership_incarnation=pb.membership_incarnation and state='ready' for share;
    if not found then raise exception 'matrix_denied'; end if;
    v_member:=pair.member; v_incarnation:=pair.membership_incarnation; v_revision:=pair.authority_epoch; v_audience:='member';
  end if;
  select * into m from atum_private.company_memberships where company=w.principal and member=v_member and state='active' for share;
  if not found or not exists(select 1 from atum.principals where id=v_member and kind='human' and state='active')
    or (v_audience='member' and m.admission_epoch is distinct from pair.membership_epoch)
    then raise exception 'matrix_denied'; end if;
  perform atum_private.company_role_v13(v_member,w.principal);
  return jsonb_build_object('owner',r.owner,'agent',r.agent,'computer',r.computer,'incarnation',r.incarnation,
    'generation',r.generation,'companyId',w.principal,'memberPrincipal',v_member,
    'membershipIncarnation',v_incarnation,'membershipEpoch',m.admission_epoch,
    'authorityGeneration',w.generation,'bindingRevision',v_revision,
    'audience',jsonb_build_object('kind',v_audience,'id',case when v_audience='company' then w.principal else v_member end),
    'payer',w.principal,'budgetScope',coalesce(v_incarnation,w.principal));
end $$;

-- Snapshot eligibility and the live binding: both take the one predicate through company_s2_binding. An agent
-- whose cutover row is not `serving` (or that has none) runs the stored predecessor, verbatim.
select pg_temp.s2_wrap('atum_private.company_runtime_scope(uuid)', array['c11ff43d95491591a95c527f29ec2bba']);
create or replace function atum_private.company_runtime_scope(p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if atum_private.company_s2_cutover_serving(p_agent) then
    return atum_private.company_s2_binding(p_agent, false);
  end if;
  return atum_private.company_runtime_scope_pre_0655(p_agent);
end $$;

select pg_temp.s2_wrap('atum_private.company_host_agent_binding(uuid)', array['db8a79640d43652bde9282f2367bac15']);
create or replace function atum_private.company_host_agent_binding(p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if atum_private.company_s2_cutover_serving(p_agent) then
    return atum_private.company_s2_binding(p_agent, true);
  end if;
  return atum_private.company_host_agent_binding_pre_0655(p_agent);
end $$;

-- ── 9. Account projection (§4.6): company-only keys under the 0543 wrap pattern ──────────────────────────────
-- Reachable only with a host credential for the matching generation (the host snapshot check). Never sets
-- `definitionRevision`, `persona` or `identityRevision`; `model` is the priced alias, never the provider id.
select pg_temp.s2_wrap('atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)', array['7e6b611609f7fea348f71da991a84045']);
create or replace function atum.agent_runtime_host_account(p_computer uuid, p_incarnation uuid, p_digest text,
  p_owner uuid, p_agent uuid, p_generation bigint) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  b jsonb; result jsonb; owner_language text := 'en';
  c atum_private.company_runtime_cutovers;
  v_role text; v_alias text; v_member_user text; v_pair_name text;
begin
  if not atum_private.company_s2_cutover_serving(p_agent) then
    return atum.agent_runtime_host_account_pre_0655(p_computer, p_incarnation, p_digest, p_owner, p_agent, p_generation);
  end if;
  if not exists (select 1 from jsonb_array_elements(atum.agent_runtime_host_snapshot(p_computer, p_incarnation, p_digest)) r
      where r->>'owner' = p_owner::text and r->>'agent' = p_agent::text and (r->>'generation')::bigint = p_generation) then
    raise exception 'runtime_binding_invalid';
  end if;
  b := atum_private.company_host_agent_binding(p_agent);
  if (b->>'owner', b->>'computer', b->>'incarnation', (b->>'generation')::bigint)
      is distinct from (p_owner::text, p_computer::text, p_incarnation::text, p_generation) then
    raise exception 'runtime_binding_invalid';
  end if;
  select * into strict c from atum_private.company_runtime_cutovers where agent = p_agent;
  v_role := case c.kind when 'company' then 'company-cos' else 'member-pair' end;
  v_alias := atum_private.company_s2_model_alias(p_owner);
  if v_alias is null or not exists (select 1 from atum_private.company_s2_policy p
      where p.company = p_owner and p.model_alias = v_alias) then
    raise exception 'runtime_binding_invalid';
  end if;
  if c.kind = 'member' then
    select hu.matrix_user into v_member_user from atum_private.company_workspaces w
      join atum.principal_identities i on i.principal = c.member and i.issuer = w.issuer
      join atum_private.human_matrix_users hu on hu.principal = i.principal and hu.issuer = i.issuer and hu.mas_user = i.subject
      where w.principal = p_owner;
    if v_member_user is null then raise exception 'runtime_binding_invalid'; end if;
    select nullif(pair.name_override, '') into v_pair_name from atum_private.company_private_cos_pairs pair
      where pair.membership_incarnation = c.membership_incarnation;
  end if;
  -- 0441 is held in production; do not bind its optional table at CREATE time (the predecessor's rule).
  if to_regclass('atum_private.owner_languages') is not null then
    execute 'select coalesce(
      (select language from atum_private.owner_languages where owner=$1),
      (select l.language from atum_private.company_workspaces w
        join atum_private.owner_languages l on l.owner=w.owner
        where w.principal=$1 and w.retired_at is null),
      ''en'')'
      into owner_language using p_owner;
  end if;
  select jsonb_build_object('ownerPrincipal', p_owner, 'agentPrincipal', p_agent, 'executorId', e.executor,
      'mxid', m.matrix_user, 'agentUserId', m.matrix_user, 'ownerUserId', null, 'ownerRoom', c.partition_room,
      'isMain', false, 'isNew', false, 'activatedAt', e.created_at, 'ownerTimeZone', 'Asia/Ho_Chi_Minh',
      'ownerLanguage', coalesce(owner_language, 'en'), 'googleConnected', false, 'firstLearningAdmitted', false,
      'model', v_alias, 'privateInstructions', '', 'matrixSession', false, 'companyBinding', b,
      'companyProfile', atum_private.s2_company_profile((b->>'memberPrincipal')::uuid, p_owner, c.kind = 'company'),
      'companyRole', v_role,
      'companyDefinition', jsonb_build_object('revision', bp.definition_revision,
        'displayName', coalesce(v_pair_name, atum_private.company_cos_name(p_owner)),
        'companyName', w.display_name, 'instructions', coalesce(bp.definition->>'soul', '')),
      'homeIdentity', jsonb_strip_nulls(jsonb_build_object('company', p_owner, 'agent', p_agent, 'role', v_role,
        'audienceKind', b#>>'{audience,kind}', 'audienceId', b#>>'{audience,id}',
        'membershipIncarnation', c.membership_incarnation, 'room', c.partition_room)),
      'contextEpoch', c.context_epoch)
      || case when c.kind = 'member' then jsonb_build_object('audienceUserId', v_member_user) else '{}'::jsonb end
    into result
    from atum.matrix_agents m
    join atum_private.cloud_enrollments e on e.owner = m.owner and e.agent = m.principal and e.executor = c.executor
    join atum_private.company_workspaces w on w.principal = m.owner
    join atum_private.company_bot_profiles bp on bp.company = m.owner
    where m.owner = p_owner and m.principal = p_agent;
  if result is null then raise exception 'runtime_binding_invalid'; end if;
  return result || jsonb_build_object('ownerDisplayName',
    atum_private.guest_owner_display_name(p_owner, result->>'ownerUserId'));
end $$;

-- ── 10. Matrix session branch (§4.4): the 0544 wrap pattern, for the shared agent and for a pair ─────────────
-- Every value is derived from the live binding; none is taken from the request. The device id is the agent id
-- with its hyphens removed (the form Shell's equality check requires and the frozen fixture carries).
select pg_temp.s2_wrap('atum.agent_runtime_matrix_session(text)', array['ed755af3e76adf7d85567093575538eb']);
create or replace function atum.agent_runtime_matrix_session(p_credential text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare b jsonb; cb jsonb; result jsonb;
begin
  b := atum.agent_runtime_credential_check(p_credential);
  if not atum_private.company_s2_cutover_serving((b->>'agent')::uuid) then
    return atum.agent_runtime_matrix_session_pre_0655(p_credential);
  end if;
  if b->>'desired' <> 'running' or b->>'state' <> 'active' then raise exception 'runtime_stale'; end if;
  cb := atum_private.company_host_agent_binding((b->>'agent')::uuid);
  if (cb->>'owner', cb->>'generation', cb->>'computer', cb->>'incarnation')
      is distinct from (b->>'owner', b->>'generation', b->>'computer', b->>'incarnation') then
    raise exception 'matrix_denied';
  end if;
  select jsonb_build_object(
      'companyRole', case cb#>>'{audience,kind}' when 'company' then 'company-cos' else 'member-pair' end,
      'owner', m.owner, 'agent', m.principal, 'masUser', m.mas_user,
      'deviceId', 'ATUM_HERMES_' || replace(m.principal::text, '-', ''),
      'generation', (cb->>'generation')::bigint, 'computer', cb->>'computer', 'incarnation', cb->>'incarnation')
      || case when cb#>>'{audience,kind}' = 'member'
        then jsonb_build_object('membershipIncarnation', cb->>'membershipIncarnation') else '{}'::jsonb end
    into result
    from atum.matrix_agents m where m.owner = (cb->>'owner')::uuid and m.principal = (cb->>'agent')::uuid;
  if result is null then raise exception 'matrix_denied'; end if;
  return result;
end $$;

-- Session ledger RPCs for Shell (Lane W). Rotation is revoke-then-create for the fixed device id:
--   1. company_s2_session_begin(credential): re-derives the live cohort projection, moves every recorded session
--      of the agent to `revoking`, drops an abandoned issue, opens one `issuing` row and returns the projection,
--      the operation id and the session ids Shell must revoke and read back first.
--   2. company_s2_session_revoked(agent, session): acknowledges one revocation after its read-back.
--   3. company_s2_session_record(credential, operation, session, expires): records the created session as the one
--      `live` row. It refuses while any prior session is not `revoked`, so a pull never leaves two live sessions.
--      If this call fails, Shell revokes the session it just created before it answers.
-- Withdrawal: company_s2_sessions_revoke_begin(agent) needs no live binding; company_s2_sessions(agent) is the
-- read-back, and an empty `open` list is the receipt of §5.6.
create function atum.company_s2_session_begin(p_credential text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare s jsonb; v_agent uuid; v_op uuid; v_revoke jsonb;
begin
  s := atum.agent_runtime_matrix_session(p_credential);
  if s->>'companyRole' is null or s->>'companyRole' not in ('company-cos', 'member-pair') then
    raise exception 'matrix_denied';
  end if;
  v_agent := (s->>'agent')::uuid;
  perform pg_advisory_xact_lock(hashtextextended('company-s2-session:' || v_agent::text, 655));
  delete from atum_private.company_s2_matrix_sessions where agent = v_agent and state = 'issuing';
  update atum_private.company_s2_matrix_sessions set state = 'revoking' where agent = v_agent and state = 'live';
  select coalesce(jsonb_agg(x.mas_session_id order by x.created_at), '[]'::jsonb) into v_revoke
    from atum_private.company_s2_matrix_sessions x where x.agent = v_agent and x.state = 'revoking';
  insert into atum_private.company_s2_matrix_sessions(agent, company, device_id, generation, computer, incarnation)
    values (v_agent, (s->>'owner')::uuid, s->>'deviceId', (s->>'generation')::bigint, (s->>'computer')::uuid,
      (s->>'incarnation')::uuid)
    returning id into v_op;
  return jsonb_build_object('schemaVersion', 1, 'operation', v_op, 'session', s, 'revoke', v_revoke);
end $$;

create function atum.company_s2_session_revoked(p_agent uuid, p_session_id text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_agent is null or coalesce(p_session_id, '') !~ '^[A-Za-z0-9]{1,255}$' then raise exception 'matrix_invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-s2-session:' || p_agent::text, 655));
  update atum_private.company_s2_matrix_sessions set state = 'revoked', revoked_at = clock_timestamp()
    where agent = p_agent and mas_session_id = p_session_id and state = 'revoking';
  if not found and not exists (select 1 from atum_private.company_s2_matrix_sessions
      where agent = p_agent and mas_session_id = p_session_id and state = 'revoked') then
    raise exception 'matrix_denied';
  end if;
  return jsonb_build_object('schemaVersion', 1, 'revoked', true);
end $$;

create function atum.company_s2_session_record(p_credential text, p_operation uuid, p_session_id text,
  p_expires_at timestamptz) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare s jsonb; v_agent uuid; row_ atum_private.company_s2_matrix_sessions;
begin
  if p_operation is null or coalesce(p_session_id, '') !~ '^[A-Za-z0-9]{1,255}$' then raise exception 'matrix_invalid'; end if;
  s := atum.agent_runtime_matrix_session(p_credential);
  if s->>'companyRole' is null or s->>'companyRole' not in ('company-cos', 'member-pair') then
    raise exception 'matrix_denied';
  end if;
  v_agent := (s->>'agent')::uuid;
  perform pg_advisory_xact_lock(hashtextextended('company-s2-session:' || v_agent::text, 655));
  select * into row_ from atum_private.company_s2_matrix_sessions where id = p_operation and agent = v_agent for update;
  if not found then raise exception 'matrix_denied'; end if;
  if row_.state = 'live' and row_.mas_session_id = p_session_id then
    return jsonb_build_object('schemaVersion', 1, 'recorded', true, 'session', s);
  end if;
  if row_.state <> 'issuing'
    or (row_.device_id, row_.generation, row_.computer, row_.incarnation)
      is distinct from (s->>'deviceId', (s->>'generation')::bigint, (s->>'computer')::uuid, (s->>'incarnation')::uuid)
    or exists (select 1 from atum_private.company_s2_matrix_sessions x
      where x.agent = v_agent and x.id <> row_.id and x.state <> 'revoked') then
    raise exception 'matrix_denied';
  end if;
  update atum_private.company_s2_matrix_sessions set state = 'live', mas_session_id = p_session_id,
    expires_at = p_expires_at, issued_at = clock_timestamp() where id = row_.id;
  return jsonb_build_object('schemaVersion', 1, 'recorded', true, 'session', s);
end $$;

create function atum.company_s2_sessions_revoke_begin(p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_revoke jsonb;
begin
  if p_agent is null then raise exception 'matrix_invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-s2-session:' || p_agent::text, 655));
  delete from atum_private.company_s2_matrix_sessions where agent = p_agent and state = 'issuing';
  update atum_private.company_s2_matrix_sessions set state = 'revoking' where agent = p_agent and state = 'live';
  select coalesce(jsonb_agg(x.mas_session_id order by x.created_at), '[]'::jsonb) into v_revoke
    from atum_private.company_s2_matrix_sessions x where x.agent = p_agent and x.state = 'revoking';
  return jsonb_build_object('schemaVersion', 1, 'deviceId', 'ATUM_HERMES_' || replace(p_agent::text, '-', ''),
    'revoke', v_revoke);
end $$;

create function atum.company_s2_sessions(p_agent uuid) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('schemaVersion', 1, 'open', coalesce(jsonb_agg(jsonb_build_object(
      'operation', x.id, 'sessionId', x.mas_session_id, 'deviceId', x.device_id, 'state', x.state,
      'issuedAt', x.issued_at) order by x.created_at) filter (where x.state <> 'revoked'), '[]'::jsonb),
    'revoked', count(*) filter (where x.state = 'revoked'))
  from atum_private.company_s2_matrix_sessions x where x.agent = p_agent
$$;

-- ── 11. No personal money, no provider key (§4.4, §6.2, §6.5) ────────────────────────────────────────────────
-- Un-negotiated chat pull: a cohort organization binding answers `company_turn`, ahead of both `company_only` and
-- `legacy`, on a profiled and on an unprofiled host. The Gateway accepts only those two there and raises on
-- anything else, so no sealed key can be opened. Every other binding takes the predecessor branch unchanged.
select pg_temp.s2_inject('atum.host_key_release(uuid,uuid,text,uuid,uuid,bigint,text,text)',
  array['0eb46524c27db226c8966e66df6824dd'],
  $m$  if p_decision is null then
    perform atum.host_model_key_check(
      p_computer, p_incarnation, p_digest, p_owner, p_agent, p_generation
    );
$m$,
  $r$  if p_decision is null then
    perform atum.host_model_key_check(
      p_computer, p_incarnation, p_digest, p_owner, p_agent, p_generation
    );
    if atum_private.company_s2_cutover_serving(p_agent) then
      return jsonb_build_object('scope', 'company_turn');
    end if;
$r$);

-- The billing loop never provisions a provider key for a cut-over agent.
select pg_temp.s2_wrap('atum.company_bot_key_ready(uuid,uuid)', array['1979f7860c732ec7fad201f24c368780']);
create or replace function atum.company_bot_key_ready(p_company uuid, p_agent uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select case when atum_private.company_s2_cutover_serving(p_agent) then false
    else atum.company_bot_key_ready_pre_0655(p_company, p_agent) end
$$;

-- ── 12. Turn lifecycle: spending (§6.3) and publication (§4.5) ───────────────────────────────────────────────
-- Every time comparison below reads clock_timestamp() AFTER the turn row lock is granted (R3-B-clock).

-- Close, step 1: no further allocation; late usage has 10 minutes. Never touches the ledger (0646:719-725).
create function atum_private.company_turn_begin_close(p_turn uuid, p_reason text) returns void
language sql security definer set search_path = pg_catalog, pg_temp as $$
  update atum_private.company_turns
    set state = 'closing', close_reason = p_reason, call_deadline = clock_timestamp() + interval '10 minutes',
        updated_at = clock_timestamp()
    where id = p_turn and state = 'open'
$$;

-- Close, steps 2 and 3, under the turn row lock (0646:729-756): once every allocated call has a charge, or at the
-- call deadline, each call still without one costs its ceiling, marked uncertain; then the parent hold is settled
-- once under `company-turn-settle:<turn>` and the result stored. Also writes `charged` on the funding reservation,
-- which is what the shared daily reader counts after settlement. This is the ONLY settlement owner of a turn hold.
create function atum_private.company_turn_finish(p_turn uuid) returns atum_private.company_turns
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.company_turns;
  v_total bigint; v_key text; v_result jsonb;
begin
  select * into r from atum_private.company_turns where id = p_turn for update;
  if not found or r.state is distinct from 'closing' then return r; end if;
  if clock_timestamp() < r.call_deadline and exists (select 1 from atum_private.company_turn_calls c
      where c.reservation = r.id and c.charged is null) then
    return r;
  end if;
  update atum_private.company_turn_calls
    set charged = ceiling, uncertain = true, charged_at = clock_timestamp()
    where reservation = r.id and charged is null;
  select coalesce(sum(charged), 0)::bigint into v_total
    from atum_private.company_turn_calls where reservation = r.id;
  v_key := 'company-turn-settle:' || r.id::text;
  v_result := ledger.settle_usage(r.hold, v_total, v_key);
  update atum_private.company_funding_reservations set charged = v_total where id = r.funding_reservation;
  update atum_private.company_turns
    set state = 'settled', charged = v_total, released = r.ceiling - v_total, settle_key = v_key,
        settle_result = v_result, settled_at = clock_timestamp(), updated_at = clock_timestamp()
    where id = r.id returning * into r;
  return r;
end $$;

-- Time-driven transitions of one row, under its lock: the 10-minute deadline closes spending and turns a `pending`
-- row into `notice(interrupted)`; an ended window becomes `complete`. A row already `reply` is unaffected by the
-- deadline (the deadline is about spending).
create function atum_private.company_turn_touch(p_turn uuid) returns atum_private.company_turns
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare r atum_private.company_turns; now_at timestamptz;
begin
  select * into r from atum_private.company_turns where id = p_turn for update;
  if not found then return r; end if;
  now_at := clock_timestamp();
  if r.admitted and r.expires_at <= now_at then
    perform atum_private.company_turn_begin_close(r.id, 'expired');
    update atum_private.company_turns set disposition = 'notice', notice_kind = 'interrupted',
        window_expires_at = now_at + interval '60 seconds', updated_at = now_at
      where id = r.id and disposition = 'pending';
  end if;
  update atum_private.company_turns set disposition = 'complete', window_expires_at = null, updated_at = now_at
    where id = r.id and disposition in ('reply', 'notice') and window_expires_at <= now_at;
  select * into r from atum_private.company_turns where id = p_turn;
  return r;
end $$;

-- Change that ends spending (§6.3). Money-only reasons close spending and leave publication untouched; every
-- other reason is a loss of publication authority: spending closes AND every row still `pending`, `reply` or
-- `notice` becomes `cancelled` (terminal), rows already `closing` or `settled` and refused rows included.
create function atum_private.company_turns_close(p_company uuid, p_agent uuid, p_member uuid, p_reason text,
  p_opened_before timestamptz default null) returns integer
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r record; n integer := 0;
  v_authority boolean := p_reason not in ('funding_unavailable', 'payer_stopped', 'model_refused');
begin
  if p_reason is null or (p_company is null and p_agent is null) then raise exception 'matrix_invalid'; end if;
  for r in select t.id from atum_private.company_turns t
      where (p_company is null or t.company = p_company) and (p_agent is null or t.agent = p_agent)
        and (p_member is null or t.member = p_member)
        and (p_opened_before is null or t.opened_at < p_opened_before)
        and (t.state = 'open' or (v_authority and t.disposition in ('pending', 'reply', 'notice')))
      order by t.id for update loop
    perform atum_private.company_turn_begin_close(r.id, p_reason);
    if v_authority then
      update atum_private.company_turns set disposition = 'cancelled', window_expires_at = null,
          cancel_reason = p_reason, updated_at = clock_timestamp()
        where id = r.id and disposition in ('pending', 'reply', 'notice');
    end if;
    n := n + 1;
  end loop;
  return n;
end $$;

-- Live authority for one turn (§6.2 step 3, §4.5 rules 4 and 5). Non-locking by design: it runs under the turn
-- row lock, and never takes the answering lock or a row share lock after it.
create function atum_private.company_turn_authority(t atum_private.company_turns) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select atum_private.company_s2_audience_live(t.agent)
    and exists (select 1 from atum_private.agent_runtime r
      join atum_private.company_runtime_cutovers c on c.agent = r.agent
      where r.agent = t.agent and r.owner = t.company and r.runtime = 'hermes' and r.state = 'active'
        and r.desired = 'running' and r.generation = t.generation and r.computer = t.computer
        and r.incarnation = t.incarnation and c.context_epoch = t.context_epoch
        and c.partition_room = t.room)
    and exists (select 1 from atum_private.company_ai_agents a where a.company = t.company and a.enabled
      and (t.audience <> 'company' or (a.agent = t.agent and a.state <> 'attention')))
    and exists (select 1 from atum_private.company_memberships m
      join atum.principals h on h.id = m.member and h.kind = 'human' and h.state = 'active'
      where m.company = t.company and m.member = t.member and m.state = 'active'
        and m.admission_epoch = (t.proof->>'membershipEpoch')::bigint)
    and case t.audience
      when 'company' then exists (select 1 from atum_private.company_channel_admissions a
          join atum_private.company_channels ch on ch.company = a.company and ch.id = a.channel
          join atum_private.company_channel_rooms cr on cr.company = ch.company and cr.channel = ch.id
          where a.company = t.company and a.member = t.member and a.channel = (t.proof->>'channelId')::uuid
            and a.state = 'active' and a.membership_epoch = (t.proof->>'membershipEpoch')::bigint
            and a.generation = (t.proof->>'admissionGeneration')::bigint
            and ch.generation = (t.proof->>'channelGeneration')::bigint
            and ch.state = 'active' and ch.visibility = 'public' and ch.system_key = 'default' and cr.room = t.room)
      else exists (select 1 from atum_private.company_private_cos_pairs p
          join atum_private.company_private_cos_bindings pb on pb.membership_incarnation = p.membership_incarnation
          where p.membership_incarnation = (t.proof->>'membershipIncarnation')::uuid and p.state = 'ready'
            and p.member = t.member and p.membership_epoch = (t.proof->>'membershipEpoch')::bigint
            and pb.agent = t.agent and pb.room = t.room)
      end
$$;

-- The stored reader proof for the room, now (§4.2.1): the manager-witnessed reconciliation for a channel; for a
-- pair the binding itself. The live Synapse reader set is Shell's proof and arrives as `readersProved`.
create function atum_private.company_turn_room_proved(t atum_private.company_turns) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select case t.audience
    when 'company' then atum_private.company_project_reader_ready_room(t.company, (t.proof->>'channelId')::uuid)
      is not distinct from t.room
    else true end
$$;

-- ── 13. The dispatcher: atum.company-turn/2 for a cohort binding, the predecessor otherwise ──────────────────
-- p_source is Shell's server-derived proof, never the guest's:
--   company: {channelId, memberPrincipal, admissionGeneration, channelGeneration, threadRootEventId,
--             readersProved, originServerTs}
--   member:  {memberPrincipal, readersProved, originServerTs}
-- `readersProved` is the live Synapse reader-set proof of §4.2.1 against company_turn_readers(); `originServerTs`
-- is the event's Synapse timestamp in milliseconds. For a non-cohort binding the two v2-only keys are removed and
-- the call is atum.s2_company_turn's, unchanged.
create function atum.company_turn(p_credential text, p_room text, p_event text, p_source jsonb, p_phase text,
  p_request jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  b jsonb; c atum_private.company_runtime_cutovers; t atum_private.company_turns;
  open_turn atum_private.company_turns; policy atum_private.company_funding_policy;
  v_agent uuid; v_company uuid; v_member uuid; v_audience text; v_digest text; v_thread text;
  v_proof jsonb; v_epoch bigint; v_refusal text; v_notice text; v_turn uuid; v_hold jsonb; v_funding uuid;
  v_event_at timestamptz; v_used bigint; v_limit bigint; v_index integer; v_count integer; v_payload text;
  now_at timestamptz;
begin
  -- The live binding for this exact bearer (answering lock, then row share locks). It is also the first statement
  -- of atum.s2_company_turn, so a refusal here is the predecessor's refusal, and the bearer is resolved only by
  -- that reviewed function: this one never hashes it. Everything that takes a share lock or the funding policy
  -- row lock happens before another turn's row is locked.
  b := atum.company_host_binding(p_credential);
  v_agent := (b->>'agent')::uuid;
  if v_agent is null or not atum_private.company_s2_cutover_serving(v_agent) then
    return atum.s2_company_turn(p_credential, p_room, p_event, p_source - 'readersProved' - 'originServerTs', p_phase);
  end if;
  v_company := (b->>'companyId')::uuid;
  v_audience := b#>>'{audience,kind}';
  select * into strict c from atum_private.company_runtime_cutovers where agent = v_agent;
  v_digest := p_request->>'capabilityDigest';
  if v_audience is null or v_audience not in ('company', 'member')
    or p_room is null or length(p_room) > 512 or p_room !~ '^![^[:space:]]+$' or p_room is distinct from c.partition_room
    or p_event is null or length(p_event) > 512 or p_event !~ '^\$[^[:space:]]+$'
    or coalesce(p_phase, '') not in ('reserve', 'check', 'settle')
    or jsonb_typeof(p_request) is distinct from 'object' or coalesce(v_digest, '') !~ '^[0-9a-f]{64}$'
    or not coalesce(atum_private.json_keys_exact(p_request, case p_phase
      when 'reserve' then array['capabilityDigest']
      when 'settle' then array['capabilityDigest', 'answered']
      else array['capabilityDigest', 'kind', 'chunkIndex', 'chunkCount', 'payloadDigest'] end), false)
    then raise exception 'matrix_denied';
  end if;
  -- Settle only needs the execution digest. A failed live read may have produced no source
  -- at all. Let Shell record that loss without inventing a sender, timestamp or admission.
  if p_phase <> 'settle' and not (p_phase = 'check' and p_source is not distinct from '{"readersProved":false}'::jsonb) then
    if jsonb_typeof(p_source) is distinct from 'object'
      or jsonb_typeof(p_source->'readersProved') is distinct from 'boolean'
      or not atum_private.json_uuid(p_source->'memberPrincipal')
      or not coalesce(atum_private.json_keys_exact(p_source, case v_audience
        when 'company' then array['channelId', 'memberPrincipal', 'admissionGeneration', 'channelGeneration',
          'threadRootEventId', 'readersProved', 'originServerTs']
        else array['memberPrincipal', 'readersProved', 'originServerTs'] end), false)
      or atum_private.json_int(p_source->'originServerTs', 0, 9007199254740991) is null
      then raise exception 'matrix_denied';
    end if;
    v_member := (p_source->>'memberPrincipal')::uuid;
    if v_audience = 'company' then
      if not atum_private.json_uuid(p_source->'channelId')
        or (p_phase = 'reserve' and (p_source->>'channelId')::uuid is distinct from c.partition_channel)
        or atum_private.json_int(p_source->'admissionGeneration', 0, 9007199254740991) is null
        or atum_private.json_int(p_source->'channelGeneration', 0, 9007199254740991) is null
        or length(p_source->>'threadRootEventId') > 512
        or coalesce(p_source->>'threadRootEventId', '') !~ '^\$[^[:space:]]+$' then
        raise exception 'matrix_denied';
      end if;
      v_thread := p_source->>'threadRootEventId';
    elsif p_phase = 'reserve' and v_member is distinct from (b->>'memberPrincipal')::uuid then
      raise exception 'matrix_denied';
    end if;
  end if;

  if p_phase = 'reserve' then
    -- Serialize admission with policy withdrawal, context changes and the health writer's
    -- partition check. A concurrent cancellation must see this row or precede the live read.
    perform 1 from atum_private.company_s2_policy where company = v_company for share;
    select * into strict c from atum_private.company_runtime_cutovers where agent = v_agent for share;
    if not atum_private.company_s2_audience_live(v_agent) or c.partition_room is distinct from p_room then
      raise exception 'matrix_denied';
    end if;
    -- Sender and room proofs, with share locks, exactly as the pilot takes them (0533:38-48). An unproved room
    -- or sender is `matrix_denied` with no row: a line would itself be a publication into an unproved room.
    if v_audience = 'company' then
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
    else
      v_epoch := (b->>'membershipEpoch')::bigint;
      v_proof := jsonb_build_object('memberPrincipal', v_member, 'membershipEpoch', v_epoch,
        'membershipIncarnation', b->>'membershipIncarnation');
    end if;
    v_event_at := to_timestamp((p_source->>'originServerTs')::numeric / 1000);
    if (p_source->>'readersProved')::boolean is not true
      or not exists (select 1 from atum_private.company_s2_health h
        join atum_private.company_s2_release rel on rel.plugin_revision = h.plugin_revision
        where h.agent = v_agent and h.healthy and h.image_label
          and h.generation = (b->>'generation')::bigint and h.computer = (b->>'computer')::uuid
          and h.incarnation = (b->>'incarnation')::uuid
          and h.reported_at > clock_timestamp() - interval '180 seconds'
          and h.joined_rooms = array[c.partition_room]
          and not exists (select 1 from unnest(h.pending_invites) x(room) where x.room <> c.partition_room)) then
      raise exception 'matrix_denied';
    end if;

    perform pg_advisory_xact_lock(hashtextextended('company-turn-reserve:' || v_agent::text, 655));
    select * into t from atum_private.company_turns where agent = v_agent and room = p_room and event = p_event for update;
    if found then
      if t.capability_digest <> v_digest then return jsonb_build_object('state', 'duplicate'); end if;
      -- A lost reserve response, retried by the same execution: the same receipt, one row.
      return case when t.admitted
        then jsonb_strip_nulls(jsonb_build_object('state', 'reserved', 'thread', t.thread))
        else jsonb_build_object('state', t.reserve_state, 'noticeKind', t.notice_kind) end;
    end if;
    if exists (select 1 from atum_private.company_turns x where x.capability_digest = v_digest)
      or v_event_at < clock_timestamp() - interval '180 seconds'
      or v_event_at > clock_timestamp() + interval '5 seconds' then
      raise exception 'matrix_denied';
    end if;

    -- Pin the ceiling before passing it to the daily reader. Waiting inside the reader with an old
    -- task_limit, then re-reading a higher limit for the hold, could spend beyond either daily cap.
    select * into policy from atum_private.company_funding_policy where company = v_company for update;
    v_refusal := case
      when policy.company is null or not policy.enabled or policy.task_limit <= 0
        or policy.company_daily_limit_micro_protons is null or policy.requester_daily_limit_micro_protons is null
        or not exists (select 1 from atum_private.company_s2_policy sp where sp.company = v_company
          and sp.model_alias = atum_private.company_s2_model_alias(v_company)) then 'policy_refused'
      when exists (select 1 from atum_private.hermes_payer_stops ps where ps.payer = v_company) then 'payer_stopped'
      end;
    -- One lock set, the existing one (§6.4): policy row, company-day and requester-day advisory locks, reader.
    -- Lock order, the same everywhere: the funding policy row first, turn rows after it. A policy change holds
    -- the policy row and then closes turn rows, so the open turn is locked only below, never before this call.
    if v_refusal is null and not atum_private.company_daily_budget_available(v_company, v_member, policy.task_limit) then
      v_refusal := 'daily_limit';
    end if;
    if v_refusal is null and v_audience = 'member' then
      -- The legacy private path's member allowance (0395:1397-1408): an explicit allowance wins.
      select u.requester_used into v_used from atum_private.company_funding_usage_0395(v_company, v_member) u;
      select coalesce((select al.allowance_micro_protons from atum_private.company_private_cos_allowances al
          where al.company = v_company and al.member = v_member),
        policy.requester_daily_limit_micro_protons, policy.company_daily_limit_micro_protons, policy.task_limit)
        into v_limit;
      if v_used + policy.task_limit > v_limit then v_refusal := 'daily_limit'; end if;
    end if;
    -- One open turn per agent; the deadline is enforced lazily here as well as by the sweep. `busy` outranks
    -- every other refusal.
    select * into open_turn from atum_private.company_turns where agent = v_agent and state = 'open' for update;
    if found then open_turn := atum_private.company_turn_touch(open_turn.id); end if;
    if c.restart_pending_at is not null or open_turn.state = 'open' then v_refusal := 'busy'; end if;
    v_turn := gen_random_uuid();
    if v_refusal is null then
      begin
        -- A `hermes-` key: both generic stale-hold jobs skip it (0457:64-69), so the turn's own finish is the
        -- one settlement owner.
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
  -- Rule 1: a foreign caller changes nothing.
  if t.capability_digest <> v_digest then return jsonb_build_object('state', 'closed'); end if;
  t := atum_private.company_turn_touch(t.id);
  now_at := clock_timestamp();

  if p_phase = 'settle' then
    if jsonb_typeof(p_request->'answered') is distinct from 'boolean' then raise exception 'matrix_denied'; end if;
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

  -- check. Rule 2: the row's disposition equals `kind` and its window is open.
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
  -- Rules 3, 4 and 5: a failed room, sender or placement proof is a loss of publication authority.
  if (p_source->>'readersProved')::boolean is not true or v_member is distinct from t.member
    or (v_audience = 'company' and (p_source - 'readersProved' - 'originServerTs')
      is distinct from (t.proof - 'membershipEpoch'))
    or not atum_private.company_turn_room_proved(t) or not atum_private.company_turn_authority(t) then
    perform atum_private.company_turn_begin_close(t.id, 'authority_lost');
    update atum_private.company_turns set disposition = 'cancelled', window_expires_at = null,
      cancel_reason = 'check_proof_failed', updated_at = now_at where id = t.id;
    return jsonb_build_object('state', 'closed');
  end if;
  -- Rule 7: a notice is exactly one locked line for the row's kind, never model text.
  if t.disposition = 'notice' and (v_count <> 1 or not exists (select 1 from atum_private.company_turn_notice_lines l
      where l.payload_digest = v_payload and l.notice_kind = t.notice_kind)) then
    return jsonb_build_object('state', 'closed');
  end if;
  -- Rule 6: the delivery plan. The first allowed check fixes chunkCount; an index is then the next one (its
  -- payload is recorded) or an index already allowed with the SAME payload digest.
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

-- The authorized reader set SQL names for a cohort room (§4.2.1). Shell compares the live Synapse set (joined
-- AND invited) with it before every reserve and every check; SQL never trusts a reader list from the host.
create function atum.company_turn_readers(p_credential text, p_room text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare b jsonb; c atum_private.company_runtime_cutovers; v_agent_user text; result jsonb;
begin
  b := atum.company_host_binding(p_credential);
  select * into c from atum_private.company_runtime_cutovers where agent = (b->>'agent')::uuid and state = 'serving';
  if not found or p_room is distinct from c.partition_room then raise exception 'matrix_denied'; end if;
  select m.matrix_user into strict v_agent_user from atum.matrix_agents m where m.owner = c.company and m.principal = c.agent;
  if c.kind = 'member' then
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
  else
    if atum_private.company_project_reader_ready_room(c.company, c.partition_channel) is distinct from p_room then
      raise exception 'matrix_denied';
    end if;
    select jsonb_build_object('schemaVersion', 1, 'audience', 'company', 'room', c.partition_room,
        'channelId', c.partition_channel, 'agentUserId', v_agent_user, 'historyVisibility', 'shared',
        -- Required, not merely allowed: the active manager for the witnessed assignment must be joined.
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
  end if;
  if result is null or (c.kind = 'company' and result->>'managerUserId' is null) then raise exception 'matrix_denied'; end if;
  return result;
end $$;

-- ── 14. Per-call money for the Gateway class `company-turn` (§6.2), cloned from 0646:1949-2051 ───────────────
-- The capability names the turn; nothing is looked up by agent. No ledger call: the parent hold covers it.
create function atum.company_turn_model_reserve(p_capability_digest text, p_request_key text, p_alias text,
  p_ceiling bigint) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.company_turns;
  c atum_private.company_turn_calls;
  v_id uuid; v_reason text; v_remaining bigint;
begin
  if coalesce(p_capability_digest, '') !~ '^[0-9a-f]{64}$' or p_request_key is null
    or length(p_request_key) not between 1 and 200 or p_alias is null or length(p_alias) not between 1 and 200
    or p_ceiling is null or p_ceiling < 1 or p_ceiling > 9007199254740991 then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  select id into v_id from atum_private.company_turns where capability_digest = p_capability_digest and admitted;
  if not found then return jsonb_build_object('state', 'denied', 'reason', 'turn_unknown'); end if;
  select * into r from atum_private.company_turns where id = v_id for update;
  if r.state <> 'open' then return jsonb_build_object('state', 'denied', 'reason', 'turn_closed'); end if;
  -- Recheck THIS row under its lock, against the wall clock read after the lock was granted.
  if r.expires_at <= clock_timestamp() then
    perform atum_private.company_turn_touch(r.id);
    return jsonb_build_object('state', 'denied', 'reason', 'turn_closed');
  end if;
  select * into c from atum_private.company_turn_calls where reservation = r.id and request_key = p_request_key;
  if found and (c.alias <> p_alias or c.ceiling <> p_ceiling) then
    return jsonb_build_object('state', 'denied', 'reason', 'request_conflict');
  end if;
  v_reason := case
    when not atum_private.company_turn_authority(r) then 'authority_lost'
    when not exists (select 1 from atum_private.company_funding_policy f
      where f.company = r.company and f.enabled and f.revision = r.policy_revision) then 'funding_unavailable'
    when exists (select 1 from atum_private.hermes_payer_stops ps where ps.payer = r.company) then 'payer_stopped'
    when p_alias is distinct from atum_private.company_s2_model_alias(r.company)
      or not exists (select 1 from atum_private.company_s2_policy sp where sp.company = r.company
        and sp.model_alias = p_alias) then 'model_refused'
    end;
  if v_reason is not null then
    -- Any failure closes this turn; its hold is settled by the close procedure, never here.
    perform atum_private.company_turn_begin_close(r.id, v_reason);
    if v_reason = 'authority_lost' then
      update atum_private.company_turns set disposition = 'cancelled', window_expires_at = null,
          cancel_reason = v_reason, updated_at = clock_timestamp()
        where id = r.id and disposition in ('pending', 'reply', 'notice');
    end if;
    return jsonb_build_object('state', 'denied', 'reason', v_reason);
  end if;
  select coalesce(r.ceiling - sum(coalesce(x.charged, x.ceiling)), r.ceiling)::bigint into v_remaining
    from atum_private.company_turn_calls x where x.reservation = r.id;
  if c.reservation is null then
    if p_ceiling > v_remaining then return jsonb_build_object('state', 'denied', 'reason', 'budget_exhausted'); end if;
    insert into atum_private.company_turn_calls(reservation, request_key, alias, ceiling)
      values (r.id, p_request_key, p_alias, p_ceiling);
    v_remaining := v_remaining - p_ceiling;
  end if;
  return jsonb_build_object('state', 'reserved', 'reservationId', r.id, 'requestKey', p_request_key,
    'payer', r.company, 'ceilingMicroProtons', p_ceiling, 'remainingMicroProtons', v_remaining);
end $$;

-- The Gateway's dispatch mark (§6.2): set as the provider call leaves, never cleared. An audit fact only; an
-- uncharged call costs its ceiling at the call deadline whether or not it is marked.
create function atum.company_turn_model_dispatched(p_reservation uuid, p_request_key text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare r atum_private.company_turns;
begin
  if p_reservation is null or p_request_key is null or length(p_request_key) not between 1 and 200 then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  -- Use the same parent-before-call lock order as charge. A released allocation must never
  -- acquire a fresh dispatch mark, even if another request has already reused its budget.
  select * into r from atum_private.company_turns where id = p_reservation for update;
  if not found or r.state is distinct from 'open' or r.expires_at <= clock_timestamp() then
    if r.state = 'open' then perform atum_private.company_turn_touch(r.id); end if;
    return jsonb_build_object('state', 'denied', 'reason', 'turn_closed');
  end if;
  update atum_private.company_turn_calls set dispatched_at = coalesce(dispatched_at, clock_timestamp())
    where reservation = p_reservation and request_key = p_request_key and charged is null;
  if not found then return jsonb_build_object('state', 'denied', 'reason', 'reservation_closed'); end if;
  return jsonb_build_object('state', 'dispatched', 'reservationId', p_reservation, 'requestKey', p_request_key);
end $$;

-- Charge, under the turn row lock. Accepted while `open` or `closing`; it needs no live authority, so usage after
-- a removal is still recorded. After the call deadline or settlement it is refused and the close is completed:
-- the company has already paid that call's ceiling, an upper bound on its cost.
create function atum.company_turn_model_charge(p_reservation uuid, p_request_key text, p_amount bigint) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.company_turns;
  c atum_private.company_turn_calls;
  v_remaining bigint;
begin
  if p_reservation is null or p_request_key is null or length(p_request_key) not between 1 and 200
    or p_amount is null or p_amount < 0 then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  select * into r from atum_private.company_turns where id = p_reservation for update;
  if not found or r.state is null or r.state = 'settled' then
    return jsonb_build_object('state', 'denied', 'reason', 'reservation_closed');
  end if;
  if r.state = 'closing' and clock_timestamp() >= r.call_deadline then
    perform atum_private.company_turn_finish(r.id);
    return jsonb_build_object('state', 'denied', 'reason', 'reservation_closed');
  end if;
  if r.state = 'open' and r.expires_at <= clock_timestamp() then
    perform atum_private.company_turn_touch(r.id);
  end if;
  select * into c from atum_private.company_turn_calls
    where reservation = r.id and request_key = p_request_key for update;
  if not found then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  if c.charged is not null then
    if c.charged <> p_amount then raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'request_conflict'; end if;
  else
    if p_amount > c.ceiling then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
    update atum_private.company_turn_calls set charged = p_amount, charged_at = clock_timestamp()
      where reservation = r.id and request_key = p_request_key;
  end if;
  select (r.ceiling - coalesce(sum(coalesce(x.charged, x.ceiling)), 0))::bigint into v_remaining
    from atum_private.company_turn_calls x where x.reservation = r.id;
  r := atum_private.company_turn_finish(r.id);
  return jsonb_build_object('state', 'charged', 'reservationId', p_reservation, 'requestKey', p_request_key,
    'chargedMicroProtons', p_amount, 'remainingMicroProtons', v_remaining);
end $$;

-- Every minute, in the Work sweep's job: expired turns close (a `pending` row becomes the one interrupted line),
-- closing turns past their call deadline or with every call charged settle, ended windows complete. Bounded
-- batches, locked rows skipped.
create function atum.company_turns_sweep(p_limit integer default 200) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r record;
  v_closed integer := 0; v_settled integer := 0; v_windows integer := 0;
  v_limit integer := least(greatest(coalesce(p_limit, 200), 1), 1000);
begin
  for r in select id from atum_private.company_turns
      where admitted and expires_at <= clock_timestamp() and (state = 'open' or disposition = 'pending')
      order by expires_at limit v_limit for update skip locked loop
    perform atum_private.company_turn_touch(r.id);
    v_closed := v_closed + 1;
  end loop;
  for r in select x.id from atum_private.company_turns x
      where x.state = 'closing' and (x.call_deadline <= clock_timestamp()
        or not exists (select 1 from atum_private.company_turn_calls c where c.reservation = x.id and c.charged is null))
      order by x.call_deadline limit v_limit for update skip locked loop
    if (atum_private.company_turn_finish(r.id)).state = 'settled' then v_settled := v_settled + 1; end if;
  end loop;
  for r in select id from atum_private.company_turns
      where disposition in ('reply', 'notice') and window_expires_at <= clock_timestamp()
      order by window_expires_at limit v_limit for update skip locked loop
    perform atum_private.company_turn_touch(r.id);
    v_windows := v_windows + 1;
  end loop;
  return jsonb_build_object('closing', v_closed, 'settled', v_settled, 'windowsEnded', v_windows);
end $$;

-- One settlement owner (R3-2): the legacy settle reads any reservation by id; it now refuses one a turn owns,
-- before its advisory lock and before the hold is read. Ownership by the turn table, not scope_kind: a pilot
-- `native_turn` row, every legacy row and every non-cohort row is referenced by no turn and is unchanged.
select pg_temp.s2_inject('atum.company_funding_settle(uuid,bigint)', array['c18db68022cdd71ce40d027cfd0ce4cf'],
  $m$  if not found then raise exception 'matrix_denied'; end if;
$m$,
  $r$  if not found then raise exception 'matrix_denied'; end if;
  if exists (select 1 from atum_private.company_turns t where t.funding_reservation = v_res.id)
    then raise exception 'matrix_denied'; end if;
$r$);

-- Owner-turn current check for the channel task tool (§4.9). For a cut-over agent: an open, unexpired v2 turn for
-- the same room, event and member, named by the calling execution's capability digest (Shell passes it as
-- `capabilityDigest` in the verified proof). Otherwise the predecessor expression, unchanged.
create function atum_private.company_s2_owner_turn_current(p_binding jsonb, p_source jsonb, p_verified jsonb)
returns boolean
language sql security definer set search_path = pg_catalog, pg_temp as $$
  select case when atum_private.company_s2_cutover_serving((p_binding->>'agent')::uuid) then
      exists (select 1 from atum_private.company_turns t
        where t.agent = (p_binding->>'agent')::uuid and t.company = (p_binding->>'payer')::uuid
          and t.room = p_source->>'room' and t.event = p_source->>'event'
          and t.admitted and t.state = 'open' and t.expires_at > clock_timestamp()
          and t.capability_digest = p_verified->>'capabilityDigest'
          and t.member::text = p_verified->>'memberPrincipal'
          and atum_private.company_turn_authority(t))
    else not exists (select 1 from atum_private.s2_company_turn_tariffs
        where agent = (p_binding->>'agent')::uuid)
      or atum_private.s2_company_board_turn_current(p_binding, p_source, p_verified) end
$$;
-- Check before the optional nativeCompanyTask marker can select a different path. The capability
-- is only for this gate. 0525 and the board writer accept an exact, smaller verified-event shape.
select pg_temp.s2_inject('atum.company_host_execute(text,jsonb,jsonb)', array['359e9f9b9e7fc4376347ae57024b9bdb'],
  $m$   if source->>'kind'='owner_turn' and p_verified->>'nativeCompanyTask'='true' then$m$ || E'\n     \n' ||
  $m$    if source->>'kind'='owner_turn' and exists (select 1 from atum_private.s2_company_turn_tariffs
      where agent=(b->>'agent')::uuid) and not atum_private.s2_company_board_turn_current(b,source,p_verified)
      then raise exception 'matrix_denied'; end if;$m$,
  $r$   if source->>'kind'='owner_turn' and atum_private.company_s2_cutover_serving(a)
       and p_verified->'nativeCompanyTask' is distinct from 'true'::jsonb then raise exception 'matrix_denied'; end if;
   if source->>'kind'='owner_turn' and p_verified->>'nativeCompanyTask'='true' then
     if not atum_private.company_s2_owner_turn_current(b,source,p_verified) then raise exception 'matrix_denied'; end if;
     if atum_private.company_s2_cutover_serving(a) then p_verified := p_verified - 'capabilityDigest'; end if;$r$);

-- ── 15. Cutover: fresh home, legacy rows retained in place (§7.3) ────────────────────────────────────────────
-- One owner: every transition below takes the answering lock first, updates the cutover row and the runtime row
-- in one transaction, and calls the native G12 function for the runtime change. Legacy rows are never moved,
-- copied or deleted.

-- The stored expression of the predecessor pause writer (0388:281-285), and-ed with the partition predicate.
create function atum_private.company_s2_membership_rewrite(p_company uuid, p_agent uuid) returns void
language sql security definer set search_path = pg_catalog, pg_temp as $$
  update atum_private.company_ai_channel_memberships membership set
    desired = a.enabled and exists (select 1 from atum_private.company_channels ch
        where ch.company = membership.company and ch.id = membership.channel and ch.state = 'active')
      and atum_private.company_s2_partition_admits(membership.company, membership.agent, membership.channel),
    updated_at = clock_timestamp()
  from atum_private.company_ai_agents a
  where membership.company = p_company and membership.agent = p_agent and a.company = p_company and a.agent = p_agent
$$;

-- Counts and one digest of the retained legacy rows, per root table (the archive's root list, 0537:36-39).
create function atum_private.company_cutover_retained(p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp set timezone = 'UTC' as $$
declare
  t record; n bigint; d text; counts jsonb := '{}'::jsonb; digests text := '';
begin
  for t in select * from (values
      ('atum_private.company_ai_runs', 'agent'), ('atum_private.cloud_agent_home', 'agent_principal'),
      ('atum_private.cloud_agent_home_history', 'agent_principal'),
      ('atum_private.agent_home_checkpoints', 'agent_principal'),
      ('atum_private.agent_home_placements', 'agent_principal'), ('atum_private.cloud_agent_queue', 'agent_principal'),
      ('atum_private.cloud_agent_outbox', 'agent_principal'), ('atum.matrix_invocations', 'agent'),
      ('atum_private.cloud_occurrences', 'agent'), ('atum_private.company_funding_reservations', 'agent')
    ) v(rel, col) order by 1 loop
    execute format('select count(*), coalesce(string_agg(md5(to_jsonb(x)::text), '''' order by md5(to_jsonb(x)::text)), '''')
      from %s x where x.%I = $1', t.rel, t.col) into n, d using p_agent;
    counts := counts || jsonb_build_object(t.rel, n);
    digests := digests || t.rel || ':' || n::text || ':' || md5(d) || ';';
  end loop;
  return jsonb_build_object('counts', counts, 'digest', encode(sha256(convert_to(digests, 'UTF8')), 'hex'));
end $$;

-- Quiescence proof (§7.3 step 3): no live lease found through the executor registry (so a pair's lease is seen),
-- expired lease rows retired, no legacy work in a live state, no funding reservation with an open hold, and no
-- unresolved session operation other than the cutover's own. Raises; returns nothing.
create function atum_private.company_cutover_quiescent(p_agent uuid, p_allow_lease boolean, p_own_operation uuid)
returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if not p_allow_lease then
    lock table atum_private.company_ai_leases, atum_private.matrix_executor_leases in share row exclusive mode;
    if exists (select 1 from atum_private.company_ai_leases l join atum.matrix_executors x on x.id = l.executor
        where x.agent = p_agent and l.expires_at > clock_timestamp())
      or exists (select 1 from atum_private.matrix_executor_leases where agent = p_agent and expires_at > clock_timestamp()) then
      raise exception 'cutover_lease_live' using errcode = '55000';
    end if;
    -- Renew and release are fenced from `prepare`; an expired row gives its holder nothing and is retired here.
    delete from atum_private.company_ai_leases l using atum.matrix_executors x
      where x.id = l.executor and x.agent = p_agent and l.expires_at <= clock_timestamp();
    delete from atum_private.matrix_executor_leases where agent = p_agent and expires_at <= clock_timestamp();
  end if;
  if exists (select 1 from atum_private.company_ai_runs r
      where (r.agent = p_agent or r.private_executor in (select x.id from atum.matrix_executors x where x.agent = p_agent))
        and r.state not in ('published', 'cancelled', 'stopped', 'failed')
        -- 0323 keeps an uncertain outcome even after publishing its status. Only a completed
        -- invocation, published delivery and settled hold prove that this is retained history.
        -- The independent queue, outbox and outstanding-hold checks below still apply.
        and not (r.state = 'uncertain' and r.scope_kind = 'company_channel' and exists (
          select 1 from atum.matrix_invocations i
          join atum_private.cloud_agent_outbox o on o.invocation_id = i.fence and o.agent_principal = i.agent
          join atum_private.company_funding_reservations f on f.id = r.reservation and f.agent = i.agent
          join ledger.holds h on h.id = f.hold
          where i.fence = r.invocation_fence and i.agent = r.agent and i.state = 'completed'
            and o.queue_seq = r.queue_seq and o.state = 'published' and h.state = 'settled')))
    or exists (select 1 from atum_private.cloud_agent_queue where agent_principal = p_agent and state not in ('done', 'dropped'))
    or exists (select 1 from atum_private.cloud_agent_outbox where agent_principal = p_agent and state not in ('published', 'superseded'))
    or exists (select 1 from atum.matrix_invocations where agent = p_agent and state <> 'completed')
    or exists (select 1 from atum_private.agent_home_checkpoints where agent_principal = p_agent and state = 'reserved')
    or exists (select 1 from atum_private.company_funding_reservations fr join ledger.holds h on h.id = fr.hold
      where fr.agent = p_agent and h.state = 'open'
        and not exists (select 1 from atum_private.company_turns t where t.funding_reservation = fr.id))
    or exists (select 1 from atum_private.company_ai_session_operations op join atum.matrix_executors x on x.id = op.executor
      where x.agent = p_agent and op.state in ('pending', 'uncertain') and op.operation is distinct from p_own_operation) then
    raise exception 'cutover_busy' using errcode = '55000';
  end if;
end $$;

-- Step 1 facts that would block a cutover, by name. Empty means none.
create function atum_private.company_cutover_blockers(p_company uuid, p_agent uuid, p_kind text, p_executor uuid)
returns text[]
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(array_agg(b.reason order by b.reason) filter (where b.failed), '{}'::text[]) from (values
    ('enrollment_not_trusted', not exists (select 1 from atum_private.cloud_enrollments e
      where e.owner = p_company and e.agent = p_agent and e.executor = p_executor and e.state = 'active' and e.trust = 'trusted'
        and e.kind = case p_kind when 'company' then 'company_ai' else 'company_private_cos' end)),
    ('agent_not_ready', case p_kind
      when 'company' then not exists (select 1 from atum_private.company_ai_agents a
        where a.company = p_company and a.agent = p_agent and a.executor = p_executor and a.enabled and a.state = 'ready')
      else not exists (select 1 from atum_private.company_private_cos_pairs p
        join atum_private.company_private_cos_bindings pb on pb.membership_incarnation = p.membership_incarnation
        where pb.company = p_company and pb.agent = p_agent and pb.executor = p_executor and p.state = 'ready') end),
    ('funding_caps_missing', not exists (select 1 from atum_private.company_funding_policy f where f.company = p_company
      and f.enabled and f.task_limit > 0 and f.company_daily_limit_micro_protons > 0
      and f.requester_daily_limit_micro_protons > 0)),
    ('model_alias_not_allowed', not exists (select 1 from atum_private.company_s2_policy sp
      where sp.company = p_company and sp.model_alias = atum_private.company_s2_model_alias(p_company))),
    ('welcome_unpublished', case p_kind
      when 'company' then exists (select 1 from atum_private.company_onboarding_welcomes w
        where w.company = p_company and w.agent = p_agent and w.state = 'pending')
      else not exists (select 1 from atum_private.company_private_cos_pairs p
        join atum_private.company_private_cos_bindings pb on pb.membership_incarnation = p.membership_incarnation
        where pb.agent = p_agent and p.greeting_state = 'published') end),
    ('usage_key_present', exists (select 1 from atum_private.hermes_usage_keys k
      where k.agent = p_agent and k.retired_at is null and (k.state->>'final')::boolean is not true)),
    ('personal_automation_residue', exists (select 1 from atum.assistants s where s.principal = p_agent)
      or exists (select 1 from atum_private.agent_routines ar where ar.agent = p_agent)),
    ('legacy_session_missing', not exists (select 1 from atum.matrix_executors x
      join atum_private.company_ai_session_operations op on op.executor = x.id and op.session_id = x.session_id
      where x.id = p_executor and x.agent = p_agent and x.session_id is not null and op.state in ('committed', 'retained'))),
    ('legacy_recovery_lineage_missing', p_kind = 'company' and (
      not exists (select 1 from atum_private.cloud_lease_generations g where g.agent = p_agent)
      or not exists (select 1 from atum_private.agent_home_placements h
        where h.owner_principal = p_company and h.agent_principal = p_agent and h.state = 'active')
      or not exists (select 1 from atum_private.company_ai_custody cu where cu.executor = p_executor)
      or not exists (select 1 from atum_private.company_ai_identity_jobs j
        where j.company = p_company and j.agent = p_agent and j.executor = p_executor and j.state = 'bound')))
  ) b(reason, failed)
$$;

create function atum_private.company_cutover_view(c atum_private.company_runtime_cutovers) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('schemaVersion', 1, 'companyId', c.company, 'agentPrincipal', c.agent, 'kind', c.kind,
    'state', c.state, 'executorId', c.executor, 'partition', case when c.partition_room is not null then
      jsonb_build_object('channelId', c.partition_channel, 'room', c.partition_room) end,
    'retainedDigest', c.retained_digest, 'legacySessionId', c.legacy_session_id,
    'legacyOperationId', c.legacy_operation, 'blockedReason', c.blocked_reason, 'contextEpoch', c.context_epoch,
    'runtime', (select to_jsonb(r) - 'ratelimit_override_receipt' from atum_private.agent_runtime r where r.agent = c.agent))
$$;

create function atum_private.company_cutover_step(p_agent uuid, p_state text, p_step text) returns atum_private.company_runtime_cutovers
language sql security definer set search_path = pg_catalog, pg_temp as $$
  update atum_private.company_runtime_cutovers set state = p_state, updated_at = clock_timestamp(),
    history = history || jsonb_build_object('step', p_step, 'from', state, 'to', p_state, 'at', clock_timestamp())
    where agent = p_agent returning *
$$;

-- Lock and load: the answering lock (exclusive), then the cutover row. Every cutover function starts here.
create function atum_private.company_cutover_load(p_company uuid, p_agent uuid) returns atum_private.company_runtime_cutovers
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare c atum_private.company_runtime_cutovers;
begin
  if p_company is null or p_agent is null then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:' || p_agent::text, 0));
  if not atum_private.agent_runtime_owner_serial(p_company) then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.company_runtime_cutovers where agent = p_agent and company = p_company for update;
  if not found then raise exception 'cutover_not_planned' using errcode = '55000'; end if;
  return c;
end $$;

-- Step 1: inventory, read-only for every legacy row. Writes only the cutover row, state `planned`.
create function atum.company_runtime_cutover_plan(p_company uuid, p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  c atum_private.company_runtime_cutovers; policy atum_private.company_s2_policy;
  v_kind text; v_executor uuid; v_member uuid; v_incarnation uuid; v_retained jsonb; v_inventory jsonb;
begin
  if p_company is null or p_agent is null then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:' || p_agent::text, 0));
  if not atum_private.agent_runtime_owner_serial(p_company) then raise exception 'matrix_denied'; end if;
  select a.executor into v_executor from atum_private.company_ai_agents a where a.company = p_company and a.agent = p_agent;
  if found then v_kind := 'company';
  else
    select pb.executor, pb.member, pb.membership_incarnation into v_executor, v_member, v_incarnation
      from atum_private.company_private_cos_bindings pb where pb.company = p_company and pb.agent = p_agent;
    if not found then raise exception 'cutover_invalid' using errcode = '22023'; end if;
    v_kind := 'member';
  end if;
  select * into policy from atum_private.company_s2_policy where company = p_company;
  if not found or not (case v_kind when 'company' then policy.shared else policy.pairs end) then
    raise exception 'cutover_not_in_cohort' using errcode = '55000';
  end if;
  select * into c from atum_private.company_runtime_cutovers where agent = p_agent for update;
  if found and (c.state not in ('planned', 'aborted_recovery_needed', 'aborted_recovery_blocked')
      or (c.state <> 'planned' and exists (select 1 from unnest(atum_private.company_cutover_blockers(
        p_company, p_agent, v_kind, v_executor)) b))) then
    raise exception 'cutover_state_invalid' using errcode = '55000';
  end if;
  v_retained := atum_private.company_cutover_retained(p_agent);
  v_inventory := jsonb_build_object('retained', v_retained->'counts',
    'blockers', to_jsonb(atum_private.company_cutover_blockers(p_company, p_agent, v_kind, v_executor)),
    'runtime', (select to_jsonb(r) - 'ratelimit_override_receipt' from atum_private.agent_runtime r where r.agent = p_agent),
    'legacySessionId', (select x.session_id from atum.matrix_executors x where x.id = v_executor),
    'rooms', coalesce((select jsonb_agg(jsonb_build_object('channelId', o.channel, 'room', o.room,
        'membership', o.membership) order by o.channel)
      from atum_private.company_ai_service_observations o where o.company = p_company and o.principal = p_agent), '[]'::jsonb),
    'plannedAt', clock_timestamp());
  insert into atum_private.company_runtime_cutovers(agent, company, kind, executor, member, membership_incarnation,
      inventory, retained_digest)
    values (p_agent, p_company, v_kind, v_executor, v_member, v_incarnation, v_inventory, v_retained->>'digest')
  on conflict (agent) do update set state = 'planned', inventory = excluded.inventory,
    retained_digest = excluded.retained_digest, executor = excluded.executor, blocked_reason = null,
    updated_at = clock_timestamp(),
    history = atum_private.company_runtime_cutovers.history
      || jsonb_build_object('step', 'plan', 'at', clock_timestamp())
  returning * into c;
  return atum_private.company_cutover_view(c) || jsonb_build_object('inventory', c.inventory);
end $$;

-- Step 2: fence when idle. A live lease is allowed here; live work or an unresolved session operation is not.
create function atum.company_runtime_cutover_prepare(p_company uuid, p_agent uuid, p_computer uuid, p_incarnation uuid,
  p_image text, p_home_root text, p_credential_binding text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  c atum_private.company_runtime_cutovers := atum_private.company_cutover_load(p_company, p_agent);
  r atum_private.agent_runtime; v_channel uuid; v_room text; v_blockers text[];
begin
  if c.state = 'prepared' then return atum_private.company_cutover_view(c); end if;
  if c.state <> 'planned' then raise exception 'cutover_state_invalid' using errcode = '55000'; end if;
  if not exists (select 1 from atum_private.company_s2_policy p where p.company = p_company
      and case c.kind when 'company' then p.shared else p.pairs end) then
    raise exception 'cutover_not_in_cohort' using errcode = '55000';
  end if;
  if not exists (select 1 from atum_private.company_s2_policy p where p.company = p_company and p.retention = 'retain_in_place') then
    raise exception 'cutover_retention_undecided' using errcode = '55000';
  end if;
  v_blockers := atum_private.company_cutover_blockers(p_company, p_agent, c.kind, c.executor);
  if cardinality(v_blockers) > 0 then
    raise exception 'cutover_blocked' using errcode = '55000', detail = array_to_string(v_blockers, ',');
  end if;
  -- The existing stale-rotation rule (0391:179-184; 0395:933-937): a pending rotation older than six minutes on
  -- a `rotating` executor is retained and the executor returns to `active`.
  with stale as (
    update atum_private.company_ai_session_operations op set state = 'retained', session_id = x.session_id,
        updated_at = clock_timestamp()
      from atum.matrix_executors x
      where x.id = c.executor and op.executor = x.id and op.state = 'pending' and op.action = 'rotate'
        and x.state = 'rotating' and x.operation_id = op.operation and x.session_id is not null
        and op.created_at <= clock_timestamp() - interval '6 minutes'
      returning op.executor)
  update atum.matrix_executors x set state = 'active', updated_at = clock_timestamp() from stale where x.id = stale.executor;
  -- (i) Nothing in flight may be left to complete through a fenced function.
  perform atum_private.company_cutover_quiescent(p_agent, true, null);
  -- (ii) The runtime row: created or verified by the native configure (its only inserting writer), then stopped.
  perform atum.agent_runtime_configure(p_company, p_agent, p_computer, p_incarnation, p_image, p_home_root, p_credential_binding);
  select * into strict r from atum_private.agent_runtime where agent = p_agent and owner = p_company for update;
  if r.runtime <> 'controller' or r.state <> 'active' then raise exception 'cutover_state_invalid' using errcode = '55000'; end if;
  update atum_private.agent_runtime set desired = 'stopped', updated_at = clock_timestamp() where agent = p_agent;
  -- (iii) The partition: from this commit the predicate excludes the agent from every other channel.
  if c.kind = 'company' then
    select ch.id, cr.room into v_channel, v_room from atum_private.company_channels ch
      join atum_private.company_channel_rooms cr on cr.company = ch.company and cr.channel = ch.id
      where ch.company = p_company and ch.system_key = 'default' and ch.state = 'active' and ch.visibility = 'public';
  else
    select pb.room into v_room from atum_private.company_private_cos_bindings pb
      where pb.membership_incarnation = c.membership_incarnation and pb.agent = p_agent;
  end if;
  if v_room is null then raise exception 'cutover_partition_unavailable' using errcode = '55000'; end if;
  -- One statement: the table's check ties a held partition to `prepared` or later.
  update atum_private.company_runtime_cutovers set partition_channel = v_channel, partition_room = v_room,
    state = 'prepared', updated_at = clock_timestamp(),
    history = history || jsonb_build_object('step', 'prepare', 'from', state, 'to', 'prepared', 'at', clock_timestamp())
    where agent = p_agent returning * into c;
  perform atum_private.company_s2_membership_rewrite(p_company, p_agent);
  return atum_private.company_cutover_view(c);
end $$;

-- Step 3: quiesced. Refuses a live lease; passes once it has expired, without anyone releasing it.
create function atum.company_runtime_cutover_quiesce(p_company uuid, p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare c atum_private.company_runtime_cutovers := atum_private.company_cutover_load(p_company, p_agent); v_retained jsonb;
begin
  if c.state = 'quiesced' then return atum_private.company_cutover_view(c); end if;
  if c.state <> 'prepared' then raise exception 'cutover_state_invalid' using errcode = '55000'; end if;
  perform atum_private.company_cutover_quiescent(p_agent, false, null);
  v_retained := atum_private.company_cutover_retained(p_agent);
  update atum_private.company_runtime_cutovers set retained_digest = v_retained->>'digest',
    inventory = inventory || jsonb_build_object('retained', v_retained->'counts') where agent = p_agent;
  return atum_private.company_cutover_view(atum_private.company_cutover_step(p_agent, 'quiesced', 'quiesce'));
end $$;

-- Step 4: the move window opens only after quiescence. The native begin enforces the rate-limit receipt.
create function atum.company_runtime_cutover_begin(p_company uuid, p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare c atum_private.company_runtime_cutovers := atum_private.company_cutover_load(p_company, p_agent);
  r atum_private.agent_runtime;
begin
  if c.state <> 'quiesced' then raise exception 'cutover_state_invalid' using errcode = '55000'; end if;
  perform atum_private.company_cutover_quiescent(p_agent, false, null);
  -- Read-back: the identity is joined to exactly the bound room, with no pending invite (§4.2.2 layer 1).
  if c.kind = 'company' and (
      exists (select 1 from atum_private.company_ai_service_observations o
        where o.company = p_company and o.principal = p_agent and o.membership in ('join', 'invite')
          and o.channel is distinct from c.partition_channel)
      or not exists (select 1 from atum_private.company_ai_service_observations o
        where o.company = p_company and o.principal = p_agent and o.channel = c.partition_channel
          and o.membership = 'join' and o.room = c.partition_room)) then
    raise exception 'cutover_membership_pending' using errcode = '55000';
  end if;
  select * into strict r from atum_private.agent_runtime where agent = p_agent and owner = p_company;
  perform atum.agent_runtime_begin(p_company, p_agent, r.generation, 'hermes', r.computer);
  return atum_private.company_cutover_view(atum_private.company_cutover_step(p_agent, 'begun', 'begin'));
end $$;

-- Step 5a: before any MAS call. SQL takes the state the ordinary abandon produces, minus `attention`.
create function atum.company_runtime_cutover_legacy_revoking(p_company uuid, p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare c atum_private.company_runtime_cutovers := atum_private.company_cutover_load(p_company, p_agent);
  x atum.matrix_executors; v_operation uuid;
begin
  if c.state = 'session_revoking' then return atum_private.company_cutover_view(c); end if;
  if c.state <> 'begun' then raise exception 'cutover_state_invalid' using errcode = '55000'; end if;
  if not exists (select 1 from atum_private.agent_runtime r where r.agent = p_agent and r.state = 'moving'
      and r.target_runtime = 'hermes' and r.moving_deadline > clock_timestamp()) then
    raise exception 'cutover_move_expired' using errcode = '55000';
  end if;
  select * into x from atum.matrix_executors where id = c.executor and agent = p_agent for update;
  select op.operation into v_operation from atum_private.company_ai_session_operations op
    where op.executor = c.executor and op.state in ('committed', 'retained') and op.session_id = x.session_id
    order by op.updated_at desc limit 1;
  -- If no operation owns the session, the step refuses and nothing has been revoked.
  if x.session_id is null or v_operation is null then raise exception 'cutover_session_unowned' using errcode = '55000'; end if;
  update atum_private.company_ai_session_operations set state = 'uncertain', updated_at = clock_timestamp()
    where operation = v_operation;
  update atum.matrix_executors set state = 'revoking', updated_at = clock_timestamp() where id = c.executor;
  update atum_private.cloud_enrollments set state = 'revoking', trust = 'recovery_needed' where executor = c.executor;
  update atum_private.company_runtime_cutovers set legacy_session_id = x.session_id, legacy_operation = v_operation
    where agent = p_agent;
  return atum_private.company_cutover_view(atum_private.company_cutover_step(p_agent, 'session_revoking', 'legacy_revoking'));
end $$;

-- Step 5c writes: exactly the ordinary `session_revoked` (0398:198-206; 0395:847-851). The session id is KEPT.
create function atum_private.company_cutover_ack_revoked(c atum_private.company_runtime_cutovers, p_evidence jsonb) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_evidence is null or p_evidence->>'sessionId' is distinct from c.legacy_session_id
    or p_evidence->'revokeReadbackVerified' is distinct from 'true'::jsonb then
    raise exception 'cutover_evidence_required' using errcode = '22023';
  end if;
  update atum.matrix_executors set state = 'revoked', expires_at = null, updated_at = clock_timestamp()
    where id = c.executor and state = 'revoking' and session_id = c.legacy_session_id;
  if not found then raise exception 'cutover_state_invalid' using errcode = '55000'; end if;
  update atum_private.company_ai_session_operations set state = 'revoked', updated_at = clock_timestamp()
    where operation = c.legacy_operation and executor = c.executor and session_id = c.legacy_session_id and state = 'uncertain';
  if not found then raise exception 'cutover_state_invalid' using errcode = '55000'; end if;
  update atum_private.cloud_enrollments set state = 'revoked', trust = 'recovery_needed' where executor = c.executor;
  if not found then raise exception 'cutover_state_invalid' using errcode = '55000'; end if;
end $$;

-- Step 5c: the SQL acknowledgement, after Shell revoked the MAS session and read the revocation back (5b).
create function atum.company_runtime_cutover_legacy_revoked(p_company uuid, p_agent uuid, p_evidence jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare c atum_private.company_runtime_cutovers := atum_private.company_cutover_load(p_company, p_agent);
begin
  if c.state = 'session_revoked' then return atum_private.company_cutover_view(c); end if;
  if c.state <> 'session_revoking' then raise exception 'cutover_state_invalid' using errcode = '55000'; end if;
  perform atum_private.company_cutover_ack_revoked(c, p_evidence);
  return atum_private.company_cutover_view(atum_private.company_cutover_step(p_agent, 'session_revoked', 'legacy_revoked'));
end $$;

-- Step 6: the point of no return. Native finish with real evidence; the retained variant of
-- company_runtime_fresh_finish: it never calls company_fresh_empty, and demands `legacyHomeFencedVerified` plus
-- the retained-row digest instead of `legacyHomeEmptyVerified`. A retained home is fenced, never attested empty.
create function atum.company_runtime_cutover_finish(p_company uuid, p_agent uuid, p_fence jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare c atum_private.company_runtime_cutovers := atum_private.company_cutover_load(p_company, p_agent);
  r atum_private.agent_runtime; manifest jsonb;
begin
  if c.state <> 'session_revoked' then raise exception 'cutover_state_invalid' using errcode = '55000'; end if;
  select * into strict r from atum_private.agent_runtime where owner = p_company and agent = p_agent for update;
  if r.runtime <> 'controller' or r.target_runtime is distinct from 'hermes' or r.manifest is not null then
    raise exception 'cutover_state_invalid' using errcode = '55000';
  end if;
  -- Stop, revoke and fenced-directory evidence belongs to the trusted operator, never fabricated in SQL.
  if jsonb_typeof(p_fence->'evidenceId') is distinct from 'string' or btrim(p_fence->>'evidenceId') = ''
    or p_fence->'freshHomeVerified' is distinct from 'true'::jsonb
    or p_fence->'legacyHomeFencedVerified' is distinct from 'true'::jsonb
    or p_fence->'oldMasSessionRevokeReadbackVerified' is distinct from 'true'::jsonb
    or p_fence->>'retainedDigest' is distinct from c.retained_digest then
    raise exception 'cutover_evidence_required' using errcode = '22023';
  end if;
  perform atum_private.company_cutover_quiescent(p_agent, false, null);
  -- The operator can withdraw consent or the retained rows can change while MAS I/O is
  -- in flight. Re-establish both before the irreversible transition to serving.
  perform 1 from atum_private.company_s2_policy p where p.company = p_company
    and p.retention = 'retain_in_place' and case c.kind when 'company' then p.shared else p.pairs end for share;
  if not found or atum_private.company_cutover_retained(p_agent)->>'digest' is distinct from c.retained_digest then
    raise exception 'cutover_evidence_required' using errcode = '22023';
  end if;
  manifest := jsonb_build_object('version', 1, 'roomFrontiers', '[]'::jsonb, 'acceptedUnanswered', '[]'::jsonb,
    'deliveryObligations', '[]'::jsonb, 'schedules', '[]'::jsonb, 'syncToken', null, 'homeGeneration', 0,
    'senderId', r.credential_binding, 'matrixDeviceId', null, 'placementMode', 'retained', 'exported', false,
    'retainedDigest', c.retained_digest, 'receipt', 'retained in place, nothing exported');
  perform atum.agent_runtime_finish(p_company, p_agent, r.generation, r.handover, manifest, p_fence);
  if c.kind = 'member' then
    -- The write the pair's teardown completion makes (0395:605), so a later teardown takes its no-session branch.
    update atum.matrix_executors set session_id = null, updated_at = clock_timestamp() where id = c.executor;
  end if;
  return atum_private.company_cutover_view(atum_private.company_cutover_step(p_agent, 'serving', 'finish'));
end $$;

-- Abort: inspects the runtime row and takes the one safe action (§7.3 table). Every branch that leaves `prepared`
-- or later clears the partition and restores memberships. From `session_revoking` the revocation is finished
-- first; from `session_revoked` the legacy recovery preconditions are rearmed, here and nowhere else.
create function atum.company_runtime_cutover_abort(p_company uuid, p_agent uuid, p_evidence jsonb default null) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare c atum_private.company_runtime_cutovers := atum_private.company_cutover_load(p_company, p_agent);
  r atum_private.agent_runtime; x atum.matrix_executors; v_from text := c.state; v_blocked text;
begin
  if c.state = 'serving' then raise exception 'cutover_serving' using errcode = '55000'; end if;
  if c.state in ('aborted_recovery_needed', 'aborted_recovery_blocked') then return atum_private.company_cutover_view(c); end if;
  if c.state = 'planned' then
    delete from atum_private.company_runtime_cutovers where agent = p_agent;
    return jsonb_build_object('schemaVersion', 1, 'companyId', p_company, 'agentPrincipal', p_agent, 'state', 'deleted');
  end if;
  if c.state = 'session_revoking' then
    -- Abort never hands a session of unknown state back to a controller.
    perform atum_private.company_cutover_ack_revoked(c, p_evidence);
  end if;
  select * into r from atum_private.agent_runtime where owner = p_company and agent = p_agent for update;
  if found and r.state = 'moving' then
    perform atum.agent_runtime_abort(p_company, p_agent, r.generation, r.handover);
  elsif found and r.runtime = 'controller' then
    -- `prepared`/`quiesced`, or a move the global expiry already ended: no handover is invented.
    update atum_private.agent_runtime set desired = 'running', updated_at = clock_timestamp() where agent = p_agent;
  end if;
  update atum_private.company_runtime_cutovers set partition_channel = null, partition_room = null,
    state = 'planned', updated_at = clock_timestamp(),
    history = history || jsonb_build_object('step', 'abort', 'from', v_from, 'to', 'planned', 'at', clock_timestamp())
    where agent = p_agent returning * into c;
  if c.kind = 'company' then perform atum_private.company_s2_membership_rewrite(p_company, p_agent); end if;
  if v_from in ('prepared', 'quiesced', 'begun') then return atum_private.company_cutover_view(c); end if;
  -- The rearm: every precondition of the existing recovery (0388:111-126; 0395:994-1028).
  delete from atum_private.company_ai_leases l where l.executor = c.executor and l.expires_at <= clock_timestamp();
  select * into x from atum.matrix_executors where id = c.executor;
  if c.kind = 'company' then
    update atum_private.company_ai_agents set state = 'attention' where company = p_company and agent = p_agent;
  else
    update atum_private.company_private_cos_identity_jobs set state = 'attention'
      where executor = c.executor and state <> 'retired';
  end if;
  v_blocked := case
    when exists (select 1 from atum_private.company_ai_session_operations op
      where op.executor = c.executor and op.state in ('pending', 'uncertain')) then 'unresolved_session_operation'
    when exists (select 1 from atum_private.company_ai_leases l where l.executor = c.executor) then 'live_lease'
    when c.kind = 'company' and (x.state <> 'revoked' or x.session_id is null) then 'executor_session_missing'
    when c.kind = 'company' and not exists (select 1 from atum_private.company_ai_session_operations op
      where op.executor = c.executor and op.state = 'revoked' and op.session_id = x.session_id) then 'revoked_operation_missing'
    when c.kind = 'company' and not exists (select 1 from atum_private.cloud_enrollments e
      where e.executor = c.executor and e.state = 'revoked' and e.trust = 'recovery_needed') then 'enrollment_not_revoked'
    when c.kind = 'company' and not exists (select 1 from atum_private.cloud_lease_generations g where g.agent = p_agent)
      then 'lease_generation_missing'
    when c.kind = 'company' and not exists (select 1 from atum_private.agent_home_placements h
      where h.owner_principal = p_company and h.agent_principal = p_agent and h.state = 'active') then 'home_placement_missing'
    when c.kind = 'company' and not exists (select 1 from atum_private.company_ai_custody cu where cu.executor = c.executor)
      then 'custody_missing'
    when c.kind = 'company' and not exists (select 1 from atum_private.company_ai_identity_jobs j
      where j.company = p_company and j.agent = p_agent and j.executor = c.executor and j.state = 'bound')
      then 'identity_job_not_bound'
    when c.kind = 'member' and not exists (select 1 from atum_private.company_private_cos_pairs p
      where p.membership_incarnation = c.membership_incarnation and p.state in ('preparing', 'ready')) then 'pair_not_recoverable'
    when c.kind = 'member' and not exists (select 1 from atum_private.company_private_cos_identity_jobs j
      where j.executor = c.executor and j.state = 'attention') then 'identity_job_not_attention'
    end;
  if v_blocked is not null then
    -- Never report a recoverable state that was not established. The operator alert is this notification.
    update atum_private.company_runtime_cutovers set blocked_reason = v_blocked, state = 'aborted_recovery_blocked'
      where agent = p_agent;
    perform pg_notify('company_s2_cutover', jsonb_build_object('agent', p_agent, 'company', p_company,
      'state', 'aborted_recovery_blocked', 'reason', v_blocked)::text);
    return atum_private.company_cutover_view(atum_private.company_cutover_step(p_agent, 'aborted_recovery_blocked', 'abort'));
  end if;
  return atum_private.company_cutover_view(atum_private.company_cutover_step(p_agent, 'aborted_recovery_needed', 'abort'));
end $$;

-- Reissue: going forward after an expired move. Re-runs quiescence and takes a fresh native begin (new handover,
-- new generation); a revocation already recorded, or begun, is kept and completed at the step the row had reached.
create function atum.company_runtime_cutover_reissue(p_company uuid, p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare c atum_private.company_runtime_cutovers := atum_private.company_cutover_load(p_company, p_agent);
  r atum_private.agent_runtime;
begin
  if c.state not in ('begun', 'session_revoking', 'session_revoked') then
    raise exception 'cutover_state_invalid' using errcode = '55000';
  end if;
  select * into strict r from atum_private.agent_runtime where owner = p_company and agent = p_agent for update;
  if r.state = 'moving' and r.moving_deadline > clock_timestamp() then
    raise exception 'cutover_move_live' using errcode = '55000';
  end if;
  if r.state = 'moving' then
    -- The global expiry's own write (0455:342-353), for this agent, when its sweep has not run yet.
    update atum_private.agent_runtime set state = 'active', desired = 'stopped', generation = generation + 1,
      handover = null, target_runtime = null, target_computer = null, moving_deadline = null
      where agent = p_agent returning * into r;
  end if;
  if r.runtime <> 'controller' or r.state <> 'active' then raise exception 'cutover_state_invalid' using errcode = '55000'; end if;
  perform atum_private.company_cutover_quiescent(p_agent, false, c.legacy_operation);
  perform atum.agent_runtime_begin(p_company, p_agent, r.generation, 'hermes', r.computer);
  update atum_private.company_runtime_cutovers set updated_at = clock_timestamp(),
    history = history || jsonb_build_object('step', 'reissue', 'at', clock_timestamp()) where agent = p_agent returning * into c;
  return atum_private.company_cutover_view(c);
end $$;

-- ── 16. Controller split: the fence on session rotation (§7.2) ───────────────────────────────────────────────
-- atum.company_ai_session_rotate_begin is not one of 0532's five. It gets the 0532 guard verbatim: the shared
-- answering lock taken before the runtime row is read, then `runtime_fenced`.
do $fence$
declare v_ddl text := pg_temp.s2_capture('atum.company_ai_session_rotate_begin(uuid,text,uuid,jsonb)', 'inject',
  array['c0212a0ed572ab54d5df0cb21fac247b']); v_changed text;
begin
  v_changed := regexp_replace(v_ddl, '(?in)^begin[ \t]*$', $guard$begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||fence_executor.agent::text,0))
 from atum.matrix_executors fence_executor where fence_executor.id=p_executor;
 if exists(select 1 from atum.matrix_executors fence_executor join atum_private.agent_runtime fence_runtime on fence_runtime.agent=fence_executor.agent
 where fence_executor.id=p_executor and (fence_runtime.runtime='hermes' or fence_runtime.state='moving' or fence_runtime.desired<>'running'))
 then raise exception 'runtime_fenced' using errcode='55000'; end if;
 $guard$);
  if v_changed = v_ddl or cardinality(string_to_array(v_changed, 'runtime_fenced')) <> 2 then
    raise exception '0655 rotation fence predecessor drift';
  end if;
  execute v_changed;
end $fence$;

-- ── 17. One partition predicate at every site that computes channel membership (§7.3, R3-3) ──────────────────
select pg_temp.s2_inject('atum_private.company_ai_membership_plan_snapshot(uuid,uuid,bigint,boolean)',
  array['61f14caeb847f111746993d34a74805f'],
  $m$      case when p_current then ai.enabled and ch.state='active' and w.retired_at is null
        else cm.desired end desired$m$,
  $r$      (case when p_current then ai.enabled and ch.state='active' and w.retired_at is null
        else cm.desired end)
        and atum_private.company_s2_partition_admits(ai.company,ai.agent,p_channel) desired$r$);
select pg_temp.s2_inject('atum_private.company_ai_membership_plan(uuid,text,uuid,uuid)',
  array['be1dc51fb7abbf0c6005cec2b3af3c91'],
  $m$        a.enabled and ch.state='active' and w.retired_at is null)$m$,
  $r$        a.enabled and ch.state='active' and w.retired_at is null
          and atum_private.company_s2_partition_admits(p_company,a.agent,p_channel))$r$);
select pg_temp.s2_inject('atum_private.company_ai_channel_sync()', array['54802b5e4fef3887129b951d2c07ee44'],
  $m$a.enabled and new.state='active')$m$,
  $r$a.enabled and new.state='active'
      and atum_private.company_s2_partition_admits(new.company,a.agent,new.id))$r$);

-- The pause writer (§7.3 "Pause and resume after cutover"). For an agent whose cutover row is `serving`: sets
-- `enabled`, increments the revision and assignment epoch, leaves the state `ready` (or `attention`), does NOT
-- touch the enrollment or the leases, and writes channel membership through the partition predicate. On disable
-- the company_ai_agents trigger below closes open turns and cancels every outstanding window. While a cutover is
-- between `prepared` and `session_revoked`, quiescence is held by the record: a real change is refused. Every
-- other agent runs the predecessor unchanged.
select pg_temp.s2_wrap('atum.company_ai_configure(uuid,uuid,jsonb)', array['8c69615529336435323a06a61b4829a3']);
create or replace function atum.company_ai_configure(p_actor uuid, p_company uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum_private.company_ai_agents; prior atum_private.company_ai_config_requests;
  c atum_private.company_runtime_cutovers;
  request_id uuid; expected_revision bigint; enabled_value boolean; result_value jsonb; v_agent uuid;
begin
  -- A planned row can become prepared while this writer waits. Choose the legacy branch
  -- only after acquiring the same answering lock as prepare and reading the partition again.
  select cut.agent into v_agent from atum_private.company_runtime_cutovers cut
    where cut.company = p_company and cut.kind = 'company';
  if v_agent is null then return atum.company_ai_configure_pre_0655(p_actor, p_company, p_input); end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:' || v_agent::text, 0));
  select * into c from atum_private.company_runtime_cutovers where agent = v_agent and partition_room is not null;
  if not found then return atum.company_ai_configure_pre_0655(p_actor, p_company, p_input); end if;
  if p_input is null or not atum_private.json_keys_exact(
      p_input,array['schemaVersion','requestId','expectedRevision','enabled'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'requestId')
    or atum_private.json_int(p_input->'expectedRevision',1,9007199254740991) is null
    or jsonb_typeof(p_input->'enabled')<>'boolean' then raise exception 'matrix_invalid'; end if;
  perform atum_private.company_role_v13(p_actor,p_company);
  perform 1 from atum_private.company_workspaces where principal=p_company and owner=p_actor for update;
  if not found then raise exception 'matrix_denied'; end if;
  request_id:=(p_input->>'requestId')::uuid;
  expected_revision:=(p_input->>'expectedRevision')::bigint;
  enabled_value:=(p_input->>'enabled')::boolean;
  perform pg_advisory_xact_lock(hashtextextended(
    'company-ai-config:'||p_actor::text||':'||request_id::text,321));
  select * into prior from atum_private.company_ai_config_requests
    where actor=p_actor and request=request_id;
  if found then
    if prior.company<>p_company or prior.input<>p_input then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return prior.result;
  end if;
  select * into a from atum_private.company_ai_agents where company=p_company for update;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  if a.revision<>expected_revision then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
  if a.enabled is distinct from enabled_value then
    if c.state <> 'serving' then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
    update atum_private.company_ai_agents set enabled=enabled_value,revision=revision+1,
      assignment_epoch=assignment_epoch+1,
      state=case when state='attention' then 'attention' else 'ready' end
      where company=p_company returning * into a;
    update atum_private.company_ai_channel_memberships membership set
      assignment_epoch=a.assignment_epoch,
      desired=enabled_value and exists(select 1 from atum_private.company_channels ch
        where ch.company=membership.company and ch.id=membership.channel and ch.state='active')
        and atum_private.company_s2_partition_admits(membership.company,membership.agent,membership.channel),
      updated_at=clock_timestamp() where membership.company=p_company;
  end if;
  result_value:=atum_private.company_ai_view(p_actor,p_company);
  insert into atum_private.company_ai_config_requests(actor,request,company,input,result)
    values(p_actor,request_id,p_company,p_input,result_value);
  return result_value;
end $$;

-- ── 18. Health report and the state branch (§4.7) ────────────────────────────────────────────────────────────
-- Display state authorizes nothing: admission, model calls and resource reads never read it.
create function atum_private.company_s2_state(a atum_private.company_ai_agents, c atum_private.company_runtime_cutovers)
returns text
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select case
    when not a.enabled then 'paused'
    when a.state = 'attention'
      or (c.state = 'serving' and h.agent is not null and (not h.healthy
        or exists (select 1 from unnest(h.joined_rooms) x(room) where x.room <> c.partition_room)
        or exists (select 1 from unnest(h.pending_invites) x(room) where x.room <> c.partition_room))) then 'attention'
    when c.state = 'serving' and atum_private.company_s2_audience_live(a.agent) and c.restart_pending_at is null
      and h.agent is not null and h.healthy and h.image_label and h.joined_rooms = array[c.partition_room]
      and h.reported_at > clock_timestamp() - interval '180 seconds'
      and exists (select 1 from atum_private.agent_runtime r where r.agent = a.agent and r.runtime = 'hermes'
        and r.state = 'active' and r.desired = 'running' and r.generation = h.generation
        and r.computer = h.computer and r.incarnation = h.incarnation)
      and exists (select 1 from atum_private.company_s2_release rel where rel.plugin_revision = h.plugin_revision)
      then 'ready'
    else 'preparing' end
  from (select 1) seed left join atum_private.company_s2_health h on h.agent = a.agent
$$;

select pg_temp.s2_wrap('atum_private.company_ai_current_state(atum_private.company_ai_agents)', array['991eaab54fb6cbad5995a22d13c10efe']);
create or replace function atum_private.company_ai_current_state(a atum_private.company_ai_agents) returns text
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select case when c.agent is null then atum_private.company_ai_current_state_pre_0655(a)
    else atum_private.company_s2_state(a, c) end
  from (select 1) seed
  left join atum_private.company_runtime_cutovers c on c.agent = a.agent and c.partition_room is not null
$$;

-- Written only by this RPC, under the host credential of the live binding. Level-triggered: every supervisor pass.
create function atum.company_s2_health_report(p_credential text, p_report jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare b jsonb; c atum_private.company_runtime_cutovers; v_agent uuid; v_started timestamptz;
  v_joined text[]; v_invites text[]; v_outside boolean;
begin
  b := atum.company_host_binding(p_credential);
  v_agent := (b->>'agent')::uuid;
  if not atum_private.company_s2_cutover_serving(v_agent) then raise exception 'matrix_denied'; end if;
  if p_report is null or not coalesce(atum_private.json_keys_exact(p_report, array['schemaVersion', 'healthy',
      'pluginRevision', 'imageLabel', 'joinedRooms', 'pendingInvites', 'containerStartedAt']), false)
    or p_report->>'schemaVersion' <> '1' or jsonb_typeof(p_report->'healthy') <> 'boolean'
    or jsonb_typeof(p_report->'imageLabel') <> 'boolean' or jsonb_typeof(p_report->'pluginRevision') <> 'string'
    or length(p_report->>'pluginRevision') not between 1 and 200
    or jsonb_typeof(p_report->'joinedRooms') <> 'array' or jsonb_typeof(p_report->'pendingInvites') <> 'array'
    or jsonb_array_length(p_report->'joinedRooms') > 256 or jsonb_array_length(p_report->'pendingInvites') > 256
    or jsonb_typeof(p_report->'containerStartedAt') <> 'string'
    or exists (select 1 from jsonb_array_elements((p_report->'joinedRooms') || (p_report->'pendingInvites')) e(v)
      where jsonb_typeof(e.v) <> 'string' or length(e.v #>> '{}') > 512 or (e.v #>> '{}') !~ '^![^[:space:]]+$') then
    raise exception 'matrix_invalid';
  end if;
  begin
    v_started := (p_report->>'containerStartedAt')::timestamptz;
  exception when others then raise exception 'matrix_invalid';
  end;
  select coalesce(array_agg(e.v #>> '{}' order by 1), '{}') into v_joined from jsonb_array_elements(p_report->'joinedRooms') e(v);
  select coalesce(array_agg(e.v #>> '{}' order by 1), '{}') into v_invites from jsonb_array_elements(p_report->'pendingInvites') e(v);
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
  select * into strict c from atum_private.company_runtime_cutovers where agent = v_agent for update;
  v_outside := exists (select 1 from unnest(v_joined || v_invites) x(room) where x.room <> c.partition_room);
  if v_outside then
    -- A joined room or an invite outside the partition: attention, and admission is refused (§4.2.2 layer 1).
    perform atum_private.company_turns_close(null, v_agent, null, 'partition_breached');
  else
    -- The capability died with the old process: a turn opened before this start is closed and cancelled.
    perform atum_private.company_turns_close(null, v_agent, null, 'container_restarted', v_started);
  end if;
  if c.restart_pending_at is not null and v_started > c.restart_pending_at then
    update atum_private.company_runtime_cutovers set restart_pending_at = null, updated_at = clock_timestamp()
      where agent = v_agent returning * into c;
  end if;
  return jsonb_build_object('schemaVersion', 1, 'recorded', true, 'restartPending', c.restart_pending_at is not null,
    'outsidePartition', v_outside);
end $$;

-- Renewal for a running adapter is a fenced between-turn restart (§4.4): marked only when the agent has no open
-- turn; `reserve` answers `busy` while the mark is set; the first health report from a later start clears it.
create function atum.company_s2_restart_request(p_company uuid, p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare c atum_private.company_runtime_cutovers := atum_private.company_cutover_load(p_company, p_agent);
begin
  if c.state <> 'serving' then raise exception 'cutover_state_invalid' using errcode = '55000'; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-turn-reserve:' || p_agent::text, 655));
  if c.restart_pending_at is null then
    perform atum_private.company_turn_touch(t.id) from atum_private.company_turns t where t.agent = p_agent and t.state = 'open';
    if exists (select 1 from atum_private.company_turns t where t.agent = p_agent and t.state = 'open') then
      return jsonb_build_object('schemaVersion', 1, 'restartPending', false, 'reason', 'turn_open');
    end if;
    update atum_private.company_runtime_cutovers set restart_pending_at = clock_timestamp(), updated_at = clock_timestamp()
      where agent = p_agent;
  end if;
  return jsonb_build_object('schemaVersion', 1, 'restartPending', true);
end $$;

-- A context-epoch advance (§5.4) is a loss of publication authority; the cutover trigger below closes and cancels.
create function atum_private.company_s2_context_advance(p_agent uuid) returns bigint
language sql security definer set search_path = pg_catalog, pg_temp as $$
  update atum_private.company_runtime_cutovers set context_epoch = context_epoch + 1, updated_at = clock_timestamp()
    where agent = p_agent returning context_epoch
$$;

-- ── 19. Close-and-cancel in the SAME transaction as the change (§6.3) ────────────────────────────────────────
-- AFTER triggers on the source tables, so every writer is covered without touching a writer's body. Each is a
-- no-op for a company with no turn row.
create function atum_private.company_turns_on_change() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_agent uuid;
begin
  case tg_table_name
    when 'company_funding_policy' then
      -- Money only: spending closes, publication is untouched.
      if tg_op = 'DELETE' then
        perform atum_private.company_turns_close(old.company, null, null, 'funding_unavailable');
      elsif not new.enabled or new.revision is distinct from old.revision then
        perform atum_private.company_turns_close(new.company, null, null, 'funding_unavailable');
      end if;
    when 'hermes_payer_stops' then
      perform atum_private.company_turns_close(new.payer, null, null, 'payer_stopped');
    when 'company_s2_policy' then
      if tg_op = 'DELETE' then
        perform atum_private.company_turns_close(old.company, null, null, 'cohort_off');
      else
        for v_agent in select c.agent from atum_private.company_runtime_cutovers c where c.company = new.company
            and ((c.kind = 'company' and old.shared and not new.shared) or (c.kind = 'member' and old.pairs and not new.pairs)) loop
          perform atum_private.company_turns_close(null, v_agent, null, 'cohort_off');
        end loop;
      end if;
    when 'company_runtime_cutovers' then
      if tg_op = 'DELETE' then
        perform atum_private.company_turns_close(null, old.agent, null, 'cutover_withdrawn');
      elsif (old.state = 'serving' and new.state <> 'serving') or new.context_epoch is distinct from old.context_epoch
        or new.partition_room is distinct from old.partition_room
        or (new.restart_pending_at is not null and old.restart_pending_at is null) then
        perform atum_private.company_turns_close(null, new.agent, null, case
          when new.state <> 'serving' then 'cutover_withdrawn'
          when new.context_epoch is distinct from old.context_epoch then 'context_epoch'
          when new.partition_room is distinct from old.partition_room then 'partition_changed'
          else 'restart_pending' end);
      end if;
    when 'company_ai_agents' then
      -- Pause or disable stops the shared agent AND every pair of the company; attention stops the shared agent.
      if old.enabled and not new.enabled then
        perform atum_private.company_turns_close(new.company, null, null, 'paused');
      elsif new.state = 'attention' and old.state <> 'attention' then
        perform atum_private.company_turns_close(null, new.agent, null, 'attention');
      end if;
    when 'company_memberships' then
      if tg_op = 'DELETE' then
        perform atum_private.company_turns_close(old.company, null, old.member, 'membership_revoked');
      elsif (old.state = 'active' and new.state <> 'active') or new.admission_epoch is distinct from old.admission_epoch then
        perform atum_private.company_turns_close(new.company, null, new.member, 'membership_revoked');
      end if;
    when 'company_private_cos_pairs' then
      if old.state = 'ready' and new.state <> 'ready' then
        perform atum_private.company_turns_close(null, pb.agent, null, 'pair_retired')
          from atum_private.company_private_cos_bindings pb where pb.membership_incarnation = new.membership_incarnation;
      end if;
    when 'company_workspaces' then
      if new.retired_at is not null and old.retired_at is null then
        perform atum_private.company_turns_close(new.principal, null, null, 'company_retired');
      end if;
    else null;
  end case;
  return null;
end $$;
create trigger company_turns_on_change after update or delete on atum_private.company_funding_policy
  for each row execute function atum_private.company_turns_on_change();
create trigger company_turns_on_change after insert on atum_private.hermes_payer_stops
  for each row execute function atum_private.company_turns_on_change();
create trigger company_turns_on_change after update or delete on atum_private.company_s2_policy
  for each row execute function atum_private.company_turns_on_change();
create trigger company_turns_on_change after update or delete on atum_private.company_runtime_cutovers
  for each row execute function atum_private.company_turns_on_change();
create trigger company_turns_on_change after update of enabled, state on atum_private.company_ai_agents
  for each row execute function atum_private.company_turns_on_change();
create trigger company_turns_on_change after update of state, admission_epoch or delete on atum_private.company_memberships
  for each row execute function atum_private.company_turns_on_change();
create trigger company_turns_on_change after update of state on atum_private.company_private_cos_pairs
  for each row execute function atum_private.company_turns_on_change();
create trigger company_turns_on_change after update of retired_at on atum_private.company_workspaces
  for each row execute function atum_private.company_turns_on_change();

-- ── 20. The Friends engine stays off for company agents (§4.8) ───────────────────────────────────────────────
-- 0612 does not check the KIND of owner. One refusal covers every writer of audience_state, guest contacts and
-- public access, for an owner or agent that holds a cutover row. Every other owner's writes are unchanged.
create function atum_private.company_s2_friends_refuse() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if exists (select 1 from atum_private.company_runtime_cutovers c where c.agent = new.agent or c.company = new.owner) then
    raise exception 'matrix_denied';
  end if;
  return new;
end $$;
create trigger company_s2_friends_refuse before insert or update on atum_private.audience_state
  for each row execute function atum_private.company_s2_friends_refuse();
create trigger company_s2_friends_refuse before insert or update on atum_private.guest_contacts
  for each row execute function atum_private.company_s2_friends_refuse();
create trigger company_s2_friends_refuse before insert or update on atum_private.agent_public_access
  for each row execute function atum_private.company_s2_friends_refuse();

-- ── 21. Reconcile gate (§4.6, R2-J): read-only, cohort-only ──────────────────────────────────────────────────
-- For the new caller class Shell checks this BEFORE the plan RPC (which writes before it returns). Both functions
-- are STABLE: they cannot write, so a non-cohort company such as `Atum Review Team` sees zero database writes.
create function atum.company_s2_reconcile_eligible(p_controller uuid, p_company uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select p_controller is not null and p_company is not null
    and exists (select 1 from atum_private.company_s2_policy p where p.company = p_company)
    and exists (select 1 from atum_private.company_ai_identity_jobs j
      where j.company = p_company and j.controller = p_controller)
$$;

create function atum.company_s2_reconcile_companies(p_controller uuid) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('schemaVersion', 1, 'companies', coalesce(jsonb_agg(
    jsonb_build_object('companyId', p.company) order by p.company), '[]'::jsonb))
  from atum_private.company_s2_policy p
  where atum.company_s2_reconcile_eligible(p_controller, p.company)
$$;

-- ── 22. Schedule, grants, finalize ───────────────────────────────────────────────────────────────────────────
-- The turn sweep runs in the every-minute Work sweep job (0646:2638-2655 registration pattern).
do $cron$
declare v_job bigint;
begin
  if to_regclass('cron.job') is not null and to_regprocedure('cron.schedule(text,text,text)') is not null then
    select jobid into v_job from cron.job where jobname = 'atum-company-work-runs' limit 1;
    if v_job is not null then perform cron.unschedule(v_job); end if;
    perform cron.schedule('atum-company-work-runs', '* * * * *',
      'select atum.company_work_runs_sweep(); select atum.company_turns_sweep()');
    if not exists (select 1 from cron.job where jobname = 'atum-company-work-runs'
        and command like '%atum.company_turns_sweep()%') then
      raise exception '0655 turn sweep was not scheduled';
    end if;
  end if;
end $cron$;

do $grants$
declare f record;
begin
  -- Nothing new is reachable by a client role. Private helpers are owner-only; RPCs are service-role only.
  for f in select p.oid::regprocedure::text as sig, n.nspname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where n.nspname in ('atum', 'atum_private') and (p.proname like 'company\_s2\_%' or p.proname like 'company\_turn%'
        or p.proname like 'company\_cutover\_%' or p.proname like 'company\_runtime\_cutover\_%')
        and p.proname not like '%\_pre\_0655' loop
    execute 'revoke all on function ' || f.sig || ' from public, anon, authenticated, service_role';
    if f.nspname = 'atum' then execute 'grant execute on function ' || f.sig || ' to service_role'; end if;
  end loop;
end $grants$;
-- The Gateway's ledger role reaches exactly the three money RPCs, as it does for Company Work.
grant execute on function atum.company_turn_model_reserve(text, text, text, bigint),
  atum.company_turn_model_charge(uuid, text, bigint),
  atum.company_turn_model_dispatched(uuid, text) to ledger_service;

update atum_private.company_s2_predecessors p
  set installed_md5 = (select md5(pr.prosrc) from pg_proc pr where pr.oid = p.signature::regprocedure);
do $verify$
begin
  if (select count(*) from atum_private.company_s2_predecessors) <> 14
    or exists (select 1 from atum_private.company_s2_predecessors where installed_md5 is null or installed_md5 = body_md5) then
    raise exception '0655 predecessor ledger incomplete';
  end if;
end $verify$;
drop function pg_temp.s2_inject(text, text[], text, text);
drop function pg_temp.s2_wrap(text, text[]);
drop function pg_temp.s2_capture(text, text, text[]);

notify pgrst, 'reload schema';
commit;
