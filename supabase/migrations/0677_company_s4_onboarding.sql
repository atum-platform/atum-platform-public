-- REQ-TEAMSPACE-SIMPLE-BASE-01 · Slice S4 · Migration 0677
-- Creation Opens Owner's CoS Chat:
--   * Durable owner-DM onboarding intents & rollout watermark in atum_private (default-OFF)
--   * Atomic enqueue in company_onboarding_channel_insert() instead of pending legacy channel welcome
--     for newly eligible non-held post-watermark creates (preserving all 1.1 / 1.12 / unversioned wire shapes)
--   * Full App Review hold exclusion (c1c00002 / c1c00001 and 0672 hold predicate stay on predecessor path)
--   * Server-derived creator/owner/incarnation under lock, leased claim, ambiguous-send recovery,
--     payload immutability, verified readback completion, first-run record per (company, owner, incarnation),
--     post-watermark create reconciliation, and owner-scoped read-only status + retry-only recovery
--
-- Standing Rule 1 (client-trust invariant):
--   * Every new table lives in atum_private with RLS enabled and zero direct grants.
--   * Every new function is SECURITY DEFINER with fixed search_path = '' and fully qualified names.
--   * Every atum.* RPC has EXECUTE revoked from PUBLIC/anon/authenticated/non-service roles and granted to
--     service_role only; every atum_private.* helper has EXECUTE revoked from all non-owner roles.
--   * Zero hash/pgcrypto calls in any new atum.* function (0028 allowlist untouched).
--   * Zero modifications to 0655/0672/0673/0675/0676 predecessor functions and zero FKs to 0672/0673 tables.
--
-- Rollback: supabase/rollbacks/0677_company_s4_onboarding.down.sql
begin;
set local lock_timeout = '5s';

-- ── 0. Guards ────────────────────────────────────────────────────────────────────────────────
do $guard$
begin
  if pg_catalog.to_regclass('atum_private.company_owner_dm_onboarding_intents') is not null
    or pg_catalog.to_regclass('atum_private.company_s4_onboarding_config') is not null
    or pg_catalog.to_regclass('atum_private.company_owner_first_run_records') is not null
    or pg_catalog.to_regclass('atum_private.company_s4_onboarding_predecessors') is not null then
    raise exception '0677 is already applied';
  end if;
  if pg_catalog.to_regclass('atum_private.company_workspaces') is null
    or pg_catalog.to_regclass('atum_private.company_channels') is null
    or pg_catalog.to_regclass('atum_private.company_memberships') is null
    or pg_catalog.to_regclass('atum_private.company_onboarding_welcomes') is null
    or pg_catalog.to_regclass('atum_private.company_ai_agents') is null
    or pg_catalog.to_regclass('atum_private.company_ai_identity_jobs') is null
    or pg_catalog.to_regclass('atum_private.company_agent_rooms') is null
    or pg_catalog.to_regclass('atum_private.company_s2_adoptions') is null
    or pg_catalog.to_regprocedure('atum_private.company_onboarding_channel_insert()') is null
    or pg_catalog.to_regprocedure('atum_private.company_rollout_is_held(uuid,uuid)') is null
    or pg_catalog.to_regprocedure('atum_private.company_multi_room_eligible(uuid,uuid)') is null
    or pg_catalog.to_regprocedure('atum_private.company_cos_name(uuid)') is null then
    raise exception '0677 requires 0368, 0648, 0655, 0672, and 0673';
  end if;
end $guard$;

-- ── 1. Predecessor Ledger (byte-for-byte rollback support) ───────────────────────────────────
create table atum_private.company_s4_onboarding_predecessors (
  signature text primary key,
  mode text not null check (mode in ('wrap', 'replace', 'inject')),
  copy_signature text,
  ddl text not null,
  body_md5 text not null check (body_md5 ~ '^[0-9a-f]{32}$'),
  installed_md5 text check (installed_md5 ~ '^[0-9a-f]{32}$'),
  captured_at timestamptz not null default pg_catalog.clock_timestamp(),
  check ((mode = 'wrap') = (copy_signature is not null))
);

create function pg_temp.s4_capture(p_signature text, p_mode text) returns text
language plpgsql set search_path = '' as $$
declare
  v_oid oid := pg_catalog.to_regprocedure(p_signature);
  v_ddl text;
  v_md5 text;
begin
  if v_oid is null then
    raise exception '0677 predecessor missing: %', p_signature;
  end if;
  select pg_catalog.md5(prosrc) into v_md5 from pg_catalog.pg_proc where oid = v_oid;
  v_ddl := pg_catalog.pg_get_functiondef(v_oid);
  insert into atum_private.company_s4_onboarding_predecessors(signature, mode, copy_signature, ddl, body_md5)
    values (p_signature, p_mode, null, v_ddl, v_md5);
  return v_ddl;
end $$;

-- ── 2. Private Tables (RLS enabled, zero direct grants) ──────────────────────────────────────

-- Rollout gate & watermark: ships default-OFF so historic companies are never greeted and
-- rollout coordinates cleanly with S2 new-company adoption.
create table atum_private.company_s4_onboarding_config (
  singleton boolean primary key default true check (singleton),
  enabled boolean not null default false,
  rollout_watermark timestamptz,
  updated_by text not null default 'migration:0677' check (pg_catalog.length(pg_catalog.btrim(updated_by)) between 1 and 128),
  updated_at timestamptz not null default pg_catalog.clock_timestamp(),
  check (not enabled or rollout_watermark is not null)
);

insert into atum_private.company_s4_onboarding_config(singleton, enabled, rollout_watermark, updated_by)
values (true, false, null, 'migration:0677');

-- Durable owner-DM onboarding intents: one per eligible post-watermark company.
-- No hard FK to 0672/0673 tables so historical LIFO rollbacks (e.g. 0646) stay cleanly decoupled.
create table atum_private.company_owner_dm_onboarding_intents (
  id uuid primary key default pg_catalog.gen_random_uuid(),
  company_id uuid not null unique references atum_private.company_workspaces(principal) on delete restrict,
  default_channel_id uuid not null,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  executor_id uuid not null,
  created_by_principal uuid not null references atum.principals(id) on delete restrict,
  target_owner_principal uuid not null references atum.principals(id) on delete restrict,
  target_admission_epoch bigint not null check (target_admission_epoch between 1 and 9007199254740991),
  target_membership_incarnation uuid,
  room_key uuid,
  room_id text check (
    room_id is null
    or (pg_catalog.length(room_id) between 4 and 512 and room_id ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$')
  ),
  locale text not null check (locale in ('en', 'vi', 'ja', 'zh', 'zh-hant')),
  transaction_id text not null unique check (transaction_id ~ '^atum-cos-welcome-[a-f0-9]{32}$'),
  payload_body text check (payload_body is null or pg_catalog.char_length(payload_body) between 1 and 2000),
  payload_sha256 text check (payload_sha256 is null or payload_sha256 ~ '^[0-9a-f]{64}$'),
  state text not null default 'pending' check (
    state in ('pending', 'claimed', 'publishing', 'published', 'suppressed', 'failed')
  ),
  suppression_reason text check (
    suppression_reason is null
    or suppression_reason in (
      'app_review_hold', 'bot_disabled', 'company_retired', 'owner_inactive',
      'duplicate_greeting', 'early_user_turn_suppressed', 'manual_suppress'
    )
  ),
  last_error text check (last_error is null or pg_catalog.length(pg_catalog.btrim(last_error)) between 1 and 200),
  attempt_count integer not null default 0 check (attempt_count >= 0),
  lease_id uuid,
  leased_by text check (leased_by is null or pg_catalog.length(pg_catalog.btrim(leased_by)) between 1 and 128),
  leased_at timestamptz,
  lease_expires_at timestamptz,
  send_started_at timestamptz,
  published_event_id text check (
    published_event_id is null
    or (pg_catalog.char_length(published_event_id) between 2 and 512 and published_event_id ~ '^\$[!-~]+$')
  ),
  published_sender_user_id text check (
    published_sender_user_id is null
    or (pg_catalog.length(published_sender_user_id) between 4 and 512 and published_sender_user_id ~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$')
  ),
  published_at timestamptz,
  readback_verified boolean not null default false,
  readback_verified_at timestamptz,
  created_at timestamptz not null default pg_catalog.clock_timestamp(),
  updated_at timestamptz not null default pg_catalog.clock_timestamp(),
  foreign key (company_id, default_channel_id) references atum_private.company_channels(company, id),
  check (transaction_id = 'atum-cos-welcome-' || pg_catalog.replace(id::text, '-', '')),
  check ((payload_body is null) = (payload_sha256 is null)),
  check ((state in ('claimed', 'publishing')) = (
    lease_id is not null and leased_by is not null and leased_at is not null and lease_expires_at is not null
  )),
  check (state <> 'publishing' or (
    room_key is not null and room_id is not null and target_membership_incarnation is not null
    and payload_body is not null and payload_sha256 is not null and send_started_at is not null
  )),
  check ((state = 'published') = (
    published_event_id is not null and published_sender_user_id is not null
    and published_at is not null and readback_verified and readback_verified_at is not null
    and room_key is not null and room_id is not null and target_membership_incarnation is not null
    and payload_body is not null and payload_sha256 is not null
  )),
  check ((state = 'suppressed') = (suppression_reason is not null))
);

create index company_owner_dm_onboarding_intents_work_idx
  on atum_private.company_owner_dm_onboarding_intents(state, lease_expires_at, created_at)
  where state in ('pending', 'claimed', 'publishing', 'failed');
create index company_owner_dm_onboarding_intents_owner_idx
  on atum_private.company_owner_dm_onboarding_intents(target_owner_principal, company_id);

-- Company/owner-incarnation first-run completion ledger.
-- Strictly scoped to (company_id, owner_principal, membership_incarnation); never reuses
-- personal account markers or owner credentials.
create table atum_private.company_owner_first_run_records (
  company_id uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  membership_incarnation uuid not null,
  intent_id uuid not null unique references atum_private.company_owner_dm_onboarding_intents(id) on delete restrict,
  room_id text not null check (pg_catalog.length(room_id) between 4 and 512 and room_id ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'),
  greeting_event_id text not null check (pg_catalog.char_length(greeting_event_id) between 2 and 512 and greeting_event_id ~ '^\$[!-~]+$'),
  locale text not null check (locale in ('en', 'vi', 'ja', 'zh', 'zh-hant')),
  completed_at timestamptz not null default pg_catalog.clock_timestamp(),
  primary key (company_id, owner_principal, membership_incarnation),
  unique (company_id, greeting_event_id)
);

do $rls$
declare t text;
begin
  foreach t in array array[
    'company_s4_onboarding_predecessors',
    'company_s4_onboarding_config',
    'company_owner_dm_onboarding_intents',
    'company_owner_first_run_records'
  ] loop
    execute pg_catalog.format('alter table atum_private.%I enable row level security', t);
    execute pg_catalog.format(
      'revoke all on atum_private.%I from public, anon, authenticated, service_role, ledger_service, '
      || 'atum_drive_ingress, atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner',
      t
    );
  end loop;
end $rls$;

-- ── 3. Internal Helpers (atum_private.*) ─────────────────────────────────────────────────────

create function atum_private.company_s4_ts(p_ts timestamptz) returns text
language sql immutable security definer set search_path = '' as $$
  select case when p_ts is null then null
    else pg_catalog.to_char(p_ts at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') end
$$;

create function atum_private.company_s4_onboarding_eligible_create(p_company uuid) returns boolean
language plpgsql stable security definer set search_path = '' as $$
declare
  cfg atum_private.company_s4_onboarding_config;
  w atum_private.company_workspaces;
begin
  if p_company is null then return false; end if;
  select * into cfg from atum_private.company_s4_onboarding_config where singleton;
  if not found or not cfg.enabled or cfg.rollout_watermark is null then
    return false;
  end if;
  select * into w from atum_private.company_workspaces where principal = p_company;
  if not found or w.retired_at is not null or w.onboarding_seed_version <> 2 then
    return false;
  end if;
  if w.created_at < cfg.rollout_watermark then
    return false;
  end if;
  if atum_private.company_rollout_is_held(w.principal, w.created_by)
    or atum_private.company_rollout_is_held(w.principal, w.owner) then
    return false;
  end if;
  return true;
end $$;

create function atum_private.company_s4_wallet_available(p_company uuid) returns bigint
language plpgsql stable security definer set search_path = '' as $$
declare v_bal bigint;
begin
  if p_company is null then return 0; end if;
  begin
    select coalesce((ledger._balances(p_company)->>'available')::bigint, 0) into v_bal;
    return greatest(0::bigint, coalesce(v_bal, 0));
  exception when others then
    return 0;
  end;
end $$;

create function atum_private.company_s4_owner_matrix_user(p_company uuid, p_owner uuid) returns text
language plpgsql stable security definer set search_path = '' as $$
declare
  v_issuer text;
  v_user text;
  v_count bigint;
begin
  select w.issuer into v_issuer from atum_private.company_workspaces w where w.principal = p_company;
  if v_issuer is null then return null; end if;
  select pg_catalog.min(hu.matrix_user), pg_catalog.count(*)
    into v_user, v_count
  from atum.principal_identities i
  join atum_private.human_matrix_users hu
    on hu.principal = i.principal and hu.issuer = i.issuer and hu.mas_user = i.subject
  where i.principal = p_owner and i.issuer = v_issuer;
  if v_count <> 1 then return null; end if;
  return v_user;
end $$;

-- Atomically enqueue ONE durable owner-DM onboarding intent for an eligible post-watermark company.
-- Server-derives creator, current owner, active admission epoch, agent, executor, and locale.
-- Zero network I/O; failed create rolls back this insert atomically.
create function atum_private.company_s4_enqueue_owner_dm_intent(
  p_company uuid,
  p_default_channel uuid
) returns uuid
language plpgsql security definer set search_path = '' as $$
declare
  w atum_private.company_workspaces;
  j atum_private.company_ai_identity_jobs;
  cm atum_private.company_memberships;
  v_id uuid;
  v_existing uuid;
  v_txn text;
begin
  if p_company is null or p_default_channel is null then
    raise exception 'matrix_invalid';
  end if;

  select * into w from atum_private.company_workspaces where principal = p_company for share;
  if not found or not atum_private.company_s4_onboarding_eligible_create(p_company) then
    return null;
  end if;

  -- Never double-enqueue if a legacy channel welcome already exists for this company.
  if exists (select 1 from atum_private.company_onboarding_welcomes where company = p_company) then
    return null;
  end if;

  select id into v_existing
  from atum_private.company_owner_dm_onboarding_intents
  where company_id = p_company;
  if found then
    return v_existing;
  end if;

  select * into j from atum_private.company_ai_identity_jobs where company = p_company;
  if not found then
    raise exception '0677 onboarding seed incomplete: missing identity job';
  end if;

  select * into cm
  from atum_private.company_memberships
  where company = p_company and member = w.owner and state = 'active' and admission_epoch > 0;
  if not found then
    raise exception '0677 onboarding seed incomplete: missing active owner membership';
  end if;

  v_id := pg_catalog.gen_random_uuid();
  v_txn := 'atum-cos-welcome-' || pg_catalog.replace(v_id::text, '-', '');

  insert into atum_private.company_owner_dm_onboarding_intents(
    id, company_id, default_channel_id, agent_principal, executor_id,
    created_by_principal, target_owner_principal, target_admission_epoch,
    locale, transaction_id, state
  ) values (
    v_id, p_company, p_default_channel, j.agent, j.executor,
    w.created_by, w.owner, cm.admission_epoch,
    w.onboarding_locale, v_txn, 'pending'
  )
  on conflict (company_id) do nothing
  returning id into v_existing;

  if v_existing is null then
    select id into v_existing
    from atum_private.company_owner_dm_onboarding_intents
    where company_id = p_company;
  end if;
  return v_existing;
end $$;

-- ── 4. Default-Channel Trigger Integration (0648:351-391) ─────────────────────────────────────
-- Preserves board, #random, naming, locale, handles, and all existing create wire shapes
-- (1.1, 1.12, unversioned). For newly eligible non-held post-watermark creates, atomically
-- enqueues ONE owner-DM onboarding intent INSTEAD OF the pending legacy channel welcome
-- (avoiding 0655:1482-1487's welcome_unpublished cutover blocker). Held scopes and pre-rollout
-- creates stay 100% on the predecessor channel welcome path.
select pg_temp.s4_capture('atum_private.company_onboarding_channel_insert()', 'replace');
drop function pg_temp.s4_capture(text, text);
create or replace function atum_private.company_onboarding_channel_insert() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  w atum_private.company_workspaces;
  b atum_private.company_boards;
  j atum_private.company_ai_identity_jobs;
  v_card uuid;
  v_body text;
  v_bot text;
  v_company text;
begin
  if new.system_key is distinct from 'default' then return new; end if;
  perform atum_private.company_onboarding_random_channel(new.company);
  select * into w from atum_private.company_workspaces where principal = new.company;
  if w.onboarding_seed_version <> 2 then return new; end if;
  select * into b from atum_private.company_boards where company = new.company;
  select * into j from atum_private.company_ai_identity_jobs where company = new.company;
  v_card := md5('atum.company-board.welcome/2:card:' || new.company::text || ':getting_started')::uuid;
  if b.company is null or j.company is null or not exists (
    select 1 from atum_private.company_board_cards where company = new.company and id = v_card
  ) then raise exception '0368 onboarding seed incomplete'; end if;

  -- S4 (0677): for newly eligible non-held post-watermark creates, enqueue one durable
  -- owner-DM onboarding intent instead of a pending legacy channel welcome.
  if atum_private.company_s4_enqueue_owner_dm_intent(new.company, new.id) is not null then
    return new;
  end if;

  -- Predecessor 0648 C-13 legacy channel welcome (held scopes + rollout-off).
  v_bot := left(atum_private.company_cos_name(new.company), 80);
  if w.onboarding_locale = 'vi' then
    v_company := left(btrim(w.display_name), greatest(1, 240 - 70 - char_length(v_bot)));
    v_body := 'Chào bạn, mình là ' || v_bot || '. Hãy kể ' || v_company || ' làm gì để mình giúp công việc tiến triển.';
  else
    v_company := left(btrim(w.display_name), greatest(1, 240 - 60 - char_length(v_bot)));
    v_body := 'Hi, I’m ' || v_bot || '. Tell me what ' || v_company || ' does and I’ll keep things moving.';
  end if;

  insert into atum_private.company_onboarding_welcomes (
    id, company, channel, board, card, agent, executor, locale, body, transaction_id
  ) values (
    md5('atum.company-welcome/1:' || new.company::text)::uuid, new.company, new.id, b.id, v_card,
    j.agent, j.executor, w.onboarding_locale, v_body,
    'atum-company-welcome-' || md5('atum.company-welcome/1:txn:' || new.company::text)
  ) on conflict (company) do nothing;
  return new;
end $$;

-- ── 5. Guard & Lifecycle Triggers on Owner-DM Onboarding Intents ─────────────────────────────

create function atum_private.company_owner_dm_onboarding_guard() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  new.updated_at := pg_catalog.clock_timestamp();

  -- Always permit suppressing an existing row; block creating/advancing held scopes.
  if tg_op = 'INSERT' or new.state in ('pending', 'claimed', 'publishing', 'published') then
    if atum_private.company_rollout_is_held(new.company_id, new.created_by_principal)
      or atum_private.company_rollout_is_held(new.company_id, new.target_owner_principal) then
      raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
    end if;
  end if;

  -- Payload immutability once frozen at first send attempt.
  if tg_op = 'UPDATE' then
    if old.payload_body is not null and new.payload_body is distinct from old.payload_body then
      raise exception 'matrix_request_conflict' using errcode = 'PT409', detail = 'payload_immutable';
    end if;
    if old.payload_sha256 is not null and new.payload_sha256 is distinct from old.payload_sha256 then
      raise exception 'matrix_request_conflict' using errcode = 'PT409', detail = 'payload_immutable';
    end if;
    if new.transaction_id is distinct from old.transaction_id then
      raise exception 'matrix_request_conflict' using errcode = 'PT409', detail = 'transaction_immutable';
    end if;
  end if;

  return new;
end $$;

create trigger a0_company_owner_dm_onboarding_guard
  before insert or update on atum_private.company_owner_dm_onboarding_intents
  for each row execute function atum_private.company_owner_dm_onboarding_guard();

create function atum_private.company_owner_dm_onboarding_on_bot_disable() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if old.enabled and not new.enabled then
    update atum_private.company_owner_dm_onboarding_intents
      set state = 'suppressed',
          suppression_reason = 'bot_disabled',
          lease_id = null,
          leased_by = null,
          leased_at = null,
          lease_expires_at = null,
          updated_at = pg_catalog.clock_timestamp()
    where company_id = new.company
      and state in ('pending', 'claimed', 'failed');
  end if;
  return null;
end $$;

create trigger z_company_owner_dm_onboarding_on_bot_disable
  after update of enabled on atum_private.company_ai_agents
  for each row execute function atum_private.company_owner_dm_onboarding_on_bot_disable();

create function atum_private.company_owner_dm_onboarding_on_workspace_retire() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if old.retired_at is null and new.retired_at is not null then
    update atum_private.company_owner_dm_onboarding_intents
      set state = 'suppressed',
          suppression_reason = 'company_retired',
          lease_id = null,
          leased_by = null,
          leased_at = null,
          lease_expires_at = null,
          updated_at = pg_catalog.clock_timestamp()
    where company_id = new.principal
      and state in ('pending', 'claimed', 'publishing', 'failed');
  end if;
  return null;
end $$;

create trigger z_company_owner_dm_onboarding_on_workspace_retire
  after update of retired_at on atum_private.company_workspaces
  for each row execute function atum_private.company_owner_dm_onboarding_on_workspace_retire();

-- ── 6. Service-Role RPCs (atum.*, ZERO hash/pgcrypto calls) ──────────────────────────────────

-- Operator/controller rollout switch with explicit rollout watermark (never greets historic companies).
create function atum.company_s4_onboarding_rollout_set(
  p_enabled boolean,
  p_actor text,
  p_watermark timestamptz default null
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  cfg atum_private.company_s4_onboarding_config;
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_watermark timestamptz;
begin
  if p_enabled is null or p_actor is null or pg_catalog.length(pg_catalog.btrim(p_actor)) not between 1 and 128 then
    raise exception 'matrix_invalid';
  end if;
  if p_watermark is not null and (not pg_catalog.isfinite(p_watermark) or p_watermark < v_now) then
    raise exception 'matrix_invalid';
  end if;

  select * into cfg from atum_private.company_s4_onboarding_config where singleton for update;
  if p_enabled then
    v_watermark := coalesce(p_watermark, case when cfg.enabled then cfg.rollout_watermark end, v_now);
  else
    v_watermark := coalesce(p_watermark, cfg.rollout_watermark);
  end if;

  update atum_private.company_s4_onboarding_config
    set enabled = p_enabled,
        rollout_watermark = v_watermark,
        updated_by = pg_catalog.btrim(p_actor),
        updated_at = v_now
  where singleton
  returning * into cfg;

  return pg_catalog.jsonb_build_object(
    'schemaVersion', 1,
    'enabled', cfg.enabled,
    'rolloutWatermark', atum_private.company_s4_ts(cfg.rollout_watermark),
    'updatedBy', cfg.updated_by,
    'updatedAt', atum_private.company_s4_ts(cfg.updated_at)
  );
end $$;

-- Reconcile committed post-watermark non-held creates missing an owner-DM onboarding intent.
-- Strictly respects rollout_watermark so historic companies are NEVER greeted.
create function atum.company_s4_onboarding_reconcile(p_limit integer default 100, p_controller uuid default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  cfg atum_private.company_s4_onboarding_config;
  r record;
  v_ids uuid[] := '{}'::uuid[];
  v_enqueued uuid;
begin
  if p_limit is null or p_limit not between 1 and 500 then
    raise exception 'matrix_invalid';
  end if;

  select * into cfg from atum_private.company_s4_onboarding_config where singleton;
  if not found or not cfg.enabled or cfg.rollout_watermark is null then
    return pg_catalog.jsonb_build_object(
      'schemaVersion', 1,
      'enabled', coalesce(cfg.enabled, false),
      'rolloutWatermark', atum_private.company_s4_ts(cfg.rollout_watermark),
      'reconciledCount', 0,
      'companyIds', '[]'::jsonb
    );
  end if;

  for r in
    select w.principal as company_id, ch.id as default_channel_id
    from atum_private.company_workspaces w
    join atum_private.company_channels ch
      on ch.company = w.principal and ch.system_key = 'default'
    join atum_private.company_ai_identity_jobs j
      on j.company = w.principal and (p_controller is null or j.controller = p_controller)
    join atum_private.company_memberships cm
      on cm.company = w.principal and cm.member = w.owner and cm.state = 'active' and cm.admission_epoch > 0
    where w.retired_at is null
      and w.onboarding_seed_version = 2
      and w.created_at >= cfg.rollout_watermark
      and not atum_private.company_rollout_is_held(w.principal, w.created_by)
      and not atum_private.company_rollout_is_held(w.principal, w.owner)
      and not exists (
        select 1 from atum_private.company_owner_dm_onboarding_intents i
        where i.company_id = w.principal
      )
      and not exists (
        select 1 from atum_private.company_onboarding_welcomes lw
        where lw.company = w.principal
      )
    order by w.created_at, w.principal
    limit p_limit
  loop
    perform pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended('company-s4-onboarding:' || r.company_id::text, 677)
    );
    v_enqueued := atum_private.company_s4_enqueue_owner_dm_intent(r.company_id, r.default_channel_id);
    if v_enqueued is not null then
      v_ids := pg_catalog.array_append(v_ids, r.company_id);
    end if;
  end loop;

  return pg_catalog.jsonb_build_object(
    'schemaVersion', 1,
    'enabled', cfg.enabled,
    'rolloutWatermark', atum_private.company_s4_ts(cfg.rollout_watermark),
    'reconciledCount', coalesce(pg_catalog.cardinality(v_ids), 0),
    'companyIds', pg_catalog.to_jsonb(v_ids)
  );
end $$;

-- Leased worker claim: returns ready or in-flight work items with server-derived creator,
-- current owner, active admission epoch, S2 adoption state, S1 owner DM room state,
-- ambiguous-send recovery flag, early inbound user-turn presence, and trusted read-only setup status.
create function atum.company_owner_dm_onboarding_claim(
  p_worker text,
  p_limit integer default 20,
  p_lease_seconds integer default 60,
  p_company uuid default null,
  p_controller uuid default null
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_items jsonb := '[]'::jsonb;
  i atum_private.company_owner_dm_onboarding_intents;
  w atum_private.company_workspaces;
  ai atum_private.company_ai_agents;
  ma atum.matrix_agents;
  cm atum_private.company_memberships;
  ad atum_private.company_s2_adoptions;
  dm atum_private.company_agent_rooms;
  v_lease_id uuid;
  v_multi_eligible boolean;
  v_incarnation uuid;
  v_owner_user text;
  v_action text;
  v_dm_status text;
  v_early_turns integer;
  v_member_count integer;
  v_base_mac_ready boolean;
  v_wallet_balance bigint;
begin
  if p_worker is null or pg_catalog.length(pg_catalog.btrim(p_worker)) not between 1 and 128
    or p_limit is null or p_limit not between 1 and 100
    or p_lease_seconds is null or p_lease_seconds not between 10 and 300 then
    raise exception 'matrix_invalid';
  end if;

  for i in
    select *
    from atum_private.company_owner_dm_onboarding_intents
    where (p_company is null or company_id = p_company)
      and (
        p_controller is null
        or exists (
          select 1 from atum_private.company_ai_identity_jobs j
          where j.company = company_id and j.controller = p_controller
        )
      )
      and (
        state in ('pending', 'failed')
        or (state in ('claimed', 'publishing') and lease_expires_at <= v_now)
      )
    -- Rotate retries behind untouched work so a cold host cannot starve later companies.
    order by updated_at, id
    limit p_limit
    for update skip locked
  loop

    perform pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended('company-s4-onboarding:' || i.company_id::text, 677)
    );

    select * into w from atum_private.company_workspaces where principal = i.company_id for share;
    if not found or w.retired_at is not null then
      update atum_private.company_owner_dm_onboarding_intents
        set state = 'suppressed', suppression_reason = 'company_retired',
            lease_id = null, leased_by = null, leased_at = null, lease_expires_at = null
      where id = i.id;
      continue;
    end if;

    -- App Review hold check (fail closed, suppress without touching held scopes).
    if atum_private.company_rollout_is_held(w.principal, i.created_by_principal)
      or atum_private.company_rollout_is_held(w.principal, w.owner) then
      update atum_private.company_owner_dm_onboarding_intents
        set state = 'suppressed', suppression_reason = 'app_review_hold',
            lease_id = null, leased_by = null, leased_at = null, lease_expires_at = null
      where id = i.id;
      continue;
    end if;

    -- Suppress if legacy channel welcome was already published.
    if exists (
      select 1 from atum_private.company_onboarding_welcomes lw
      where lw.company = i.company_id and lw.state = 'published'
    ) then
      update atum_private.company_owner_dm_onboarding_intents
        set state = 'suppressed', suppression_reason = 'duplicate_greeting',
            lease_id = null, leased_by = null, leased_at = null, lease_expires_at = null
      where id = i.id;
      continue;
    end if;

    select * into ai from atum_private.company_ai_agents where company = i.company_id and agent = i.agent_principal;
    if found and not ai.enabled and i.state <> 'publishing' then
      update atum_private.company_owner_dm_onboarding_intents
        set state = 'suppressed', suppression_reason = 'bot_disabled',
            lease_id = null, leased_by = null, leased_at = null, lease_expires_at = null
      where id = i.id;
      continue;
    end if;

    -- Server-derive current active human owner & epoch (handles ownership transfer cleanly).
    select cm_row.* into cm
    from atum_private.company_memberships cm_row
    join atum.principals h on h.id = cm_row.member and h.kind = 'human' and h.state = 'active'
    where cm_row.company = i.company_id and cm_row.member = w.owner
      and cm_row.state = 'active' and cm_row.admission_epoch > 0 for share of cm_row, h;
    -- Never recover a former owner's ambiguous send as the new owner's greeting.
    if not found or (i.state = 'publishing' and (
        i.target_owner_principal is distinct from cm.member
        or i.target_admission_epoch is distinct from cm.admission_epoch)) then
      update atum_private.company_owner_dm_onboarding_intents
        set state = 'suppressed', suppression_reason = 'owner_inactive',
            lease_id = null, leased_by = null, leased_at = null, lease_expires_at = null
      where id = i.id;
      continue;
    end if;

    -- If ownership transferred BEFORE publishing began, retarget to the new active owner.
    if i.state <> 'publishing' and (
      i.target_owner_principal is distinct from cm.member
      or i.target_admission_epoch is distinct from cm.admission_epoch
    ) then
      update atum_private.company_owner_dm_onboarding_intents
        set target_owner_principal = cm.member,
            target_admission_epoch = cm.admission_epoch,
            target_membership_incarnation = null,
            room_key = null,
            room_id = null
      where id = i.id
      returning * into i;
    end if;

    -- Resolve S2 adoption, S1 multi-room eligibility, and owner DM room.
    select * into ad from atum_private.company_s2_adoptions
      where company = i.company_id and agent = i.agent_principal;
    v_multi_eligible := atum_private.company_multi_room_eligible(i.company_id, i.target_owner_principal);

    v_incarnation := null;
    dm := null;
    if v_multi_eligible then
      begin
        v_incarnation := atum_private.company_agent_room_incarnation(
          i.company_id, i.target_owner_principal, i.target_admission_epoch
        );
      exception when others then
        v_incarnation := null;
      end;

      select * into dm
      from atum_private.company_agent_rooms
      where company = i.company_id and agent = i.agent_principal and kind = 'dm'
        and member = i.target_owner_principal and admission_epoch = i.target_admission_epoch
        and status in ('pending', 'open')
      limit 1;
    end if;

    -- Duplicate greeting suppression check (first-run record or DM room already published).
    if (v_incarnation is not null and exists (
        select 1 from atum_private.company_owner_first_run_records fr
        where fr.company_id = i.company_id
          and fr.owner_principal = i.target_owner_principal
          and fr.membership_incarnation = v_incarnation
      ))
      or (dm.id is not null and dm.greeting_state = 'published' and i.state <> 'publishing')
    then
      update atum_private.company_owner_dm_onboarding_intents
        set state = 'suppressed', suppression_reason = 'duplicate_greeting',
            lease_id = null, leased_by = null, leased_at = null, lease_expires_at = null
      where id = i.id;
      continue;
    end if;

    select * into ma from atum.matrix_agents where owner = i.company_id and principal = i.agent_principal;
    v_owner_user := atum_private.company_s4_owner_matrix_user(i.company_id, i.target_owner_principal);

    if i.state = 'publishing' then
      v_action := 'recover_send';
    elsif not v_multi_eligible then
      v_action := 'adopt_s2';
    elsif dm.id is null or dm.status <> 'open' or dm.room_id is null then
      v_action := 'bootstrap_owner_dm';
    else
      v_action := 'send_welcome';
    end if;

    v_dm_status := case
      when dm.id is null then 'uncreated'
      else dm.status
    end;

    -- Check for any early inbound user turn in this DM room (for serialization without dropping).
    select pg_catalog.count(*)::integer into v_early_turns
    from atum_private.company_turns t
    where t.company = i.company_id and t.agent = i.agent_principal
      and t.audience = 'member' and t.member = i.target_owner_principal
      and t.room = coalesce(i.room_id, dm.room_id);

    -- Trusted read-only setup status for deterministic onboarding copy.
    select pg_catalog.count(*)::integer into v_member_count
    from atum_private.company_memberships m
    where m.company = i.company_id and m.state = 'active';

    if pg_catalog.to_regclass('atum_private.company_base_macs') is not null then
      execute 'select exists (select 1 from atum_private.company_base_macs where company_id = $1 and state = ''active'' and expires_at > pg_catalog.clock_timestamp())'
        into v_base_mac_ready using i.company_id;
    else
      v_base_mac_ready := false;
    end if;
    v_wallet_balance := atum_private.company_s4_wallet_available(i.company_id);

    v_lease_id := pg_catalog.gen_random_uuid();
    update atum_private.company_owner_dm_onboarding_intents
      set state = case when state = 'publishing' then 'publishing' else 'claimed' end,
          target_membership_incarnation = case when state = 'publishing' then target_membership_incarnation
            else coalesce(dm.membership_incarnation, v_incarnation) end,
          room_key = case when state = 'publishing' then room_key else dm.id end,
          room_id = case when state = 'publishing' then room_id else dm.room_id end,
          lease_id = v_lease_id,
          leased_by = pg_catalog.btrim(p_worker),
          leased_at = v_now,
          lease_expires_at = v_now + pg_catalog.make_interval(secs => p_lease_seconds),
          attempt_count = attempt_count + 1
    where id = i.id
    returning * into i;

    v_items := v_items || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'schemaVersion', 1,
      'intentId', i.id,
      'leaseId', i.lease_id,
      'leaseExpiresAt', atum_private.company_s4_ts(i.lease_expires_at),
      'action', v_action,
      'state', i.state,
      'attemptCount', i.attempt_count,
      'companyId', i.company_id,
      'companyDisplayName', w.display_name,
      'defaultChannelId', i.default_channel_id,
      'agentPrincipal', i.agent_principal,
      'executorId', i.executor_id,
      'agentUserId', ma.matrix_user,
      'botDisplayName', atum_private.company_cos_name(i.company_id),
      'createdByPrincipal', i.created_by_principal,
      'targetOwnerPrincipal', i.target_owner_principal,
      'ownerUserId', v_owner_user,
      'targetAdmissionEpoch', i.target_admission_epoch,
      'targetMembershipIncarnation', i.target_membership_incarnation,
      'adoptionState', coalesce(ad.state, 'unplanned'),
      'multiRoomEligible', v_multi_eligible,
      'dmRoomStatus', v_dm_status,
      'dmOperationId', dm.operation_id,
      'roomKey', i.room_key,
      'roomId', i.room_id,
      'locale', i.locale,
      'transactionId', i.transaction_id,
      'payloadBody', i.payload_body,
      'payloadSha256', i.payload_sha256,
      'sendStartedAt', atum_private.company_s4_ts(i.send_started_at),
      'hasEarlyUserTurn', (coalesce(v_early_turns, 0) > 0),
      'setupStatus', pg_catalog.jsonb_build_object(
        'memberCount', coalesce(v_member_count, 1),
        'needsInvites', (coalesce(v_member_count, 1) <= 1),
        'baseMacReady', coalesce(v_base_mac_ready, false),
        'walletBalanceMicroProtons', v_wallet_balance,
        'funded', (v_wallet_balance > 0)
      )
    ));
  end loop;

  return pg_catalog.jsonb_build_object(
    'schemaVersion', 1,
    'items', v_items
  );
end $$;

-- Freeze immutable payload and recheck ownership, epoch, room open state, exact joined audience,
-- and duplicate-greeting invariants immediately before transmitting the non-model Matrix welcome.
create function atum.company_owner_dm_onboarding_mark_publishing(
  p_intent_id uuid,
  p_lease_id uuid,
  p_room_key uuid,
  p_room_id text,
  p_payload_body text,
  p_payload_sha256 text,
  p_joined_user_ids text[]
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_now timestamptz := pg_catalog.clock_timestamp();
  i atum_private.company_owner_dm_onboarding_intents;
  w atum_private.company_workspaces;
  ai atum_private.company_ai_agents;
  ma atum.matrix_agents;
  cm atum_private.company_memberships;
  dm atum_private.company_agent_rooms;
  v_owner_user text;
  v_joined_distinct text[];
  v_expected text[];
  v_early_turns integer;
begin
  if p_intent_id is null or p_lease_id is null or p_room_key is null
    or coalesce(p_room_id, '') !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or p_payload_body is null or pg_catalog.char_length(p_payload_body) not between 1 and 2000
    or coalesce(p_payload_sha256, '') !~ '^[0-9a-f]{64}$'
    or p_joined_user_ids is null or pg_catalog.cardinality(p_joined_user_ids) <> 2 then
    raise exception 'matrix_invalid';
  end if;

  select * into i from atum_private.company_owner_dm_onboarding_intents where id = p_intent_id;
  if not found then raise exception 'matrix_not_found'; end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('company-s4-onboarding:' || i.company_id::text, 677)
  );
  select * into w from atum_private.company_workspaces where principal = i.company_id for share;
  select * into i from atum_private.company_owner_dm_onboarding_intents where id = p_intent_id for update;

  if i.state not in ('claimed', 'publishing')
    or i.lease_id is distinct from p_lease_id
    or i.lease_expires_at <= pg_catalog.clock_timestamp() then
    raise exception 'matrix_denied';
  end if;

  if w.principal is null or w.retired_at is not null then
    raise exception 'matrix_denied';
  end if;

  if atum_private.company_rollout_is_held(w.principal, i.created_by_principal)
    or atum_private.company_rollout_is_held(w.principal, w.owner)
    or atum_private.company_rollout_is_held(w.principal, i.target_owner_principal) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;

  -- Recheck current ownership & epoch under lock (owner transfer or departure aborts send!).
  if w.owner is distinct from i.target_owner_principal then
    raise exception 'matrix_request_conflict' using errcode = 'PT409', detail = 'owner_changed';
  end if;

  select cm_row.* into cm
  from atum_private.company_memberships cm_row
  join atum.principals h on h.id = cm_row.member and h.kind = 'human' and h.state = 'active'
  where cm_row.company = i.company_id and cm_row.member = i.target_owner_principal
    and cm_row.state = 'active' and cm_row.admission_epoch = i.target_admission_epoch
  for share of cm_row, h;
  if not found then
    raise exception 'matrix_denied';
  end if;

  select * into ai from atum_private.company_ai_agents
    where company = i.company_id and agent = i.agent_principal and enabled for share;
  if not found then
    raise exception 'matrix_denied';
  end if;

  if not atum_private.company_multi_room_eligible(i.company_id, i.target_owner_principal) then
    raise exception 'matrix_denied';
  end if;

  -- Verify exact S1 open DM room binding for this owner + epoch.
  select * into dm from atum_private.company_agent_rooms
    where id = p_room_key and company = i.company_id and agent = i.agent_principal
      and kind = 'dm' and status = 'open' and room_id = p_room_id
      and member = i.target_owner_principal and admission_epoch = i.target_admission_epoch
      and id = i.room_key and executor = i.executor_id
      and membership_incarnation = i.target_membership_incarnation
      and membership_incarnation = atum_private.company_agent_room_incarnation(
        i.company_id, i.target_owner_principal, i.target_admission_epoch)
    for update;
  if not found then
    raise exception 'matrix_denied';
  end if;

  -- Verify exact 2-member joined audience = {ownerMatrixUserId, agentMatrixUserId}.
  select * into ma from atum.matrix_agents where owner = i.company_id and principal = i.agent_principal;
  v_owner_user := atum_private.company_s4_owner_matrix_user(i.company_id, i.target_owner_principal);
  if ma.matrix_user is null or v_owner_user is null or ma.matrix_user = v_owner_user then
    raise exception 'matrix_denied';
  end if;

  select pg_catalog.array_agg(distinct u order by u) into v_joined_distinct
    from pg_catalog.unnest(p_joined_user_ids) as u;
  select pg_catalog.array_agg(u order by u) into v_expected
    from pg_catalog.unnest(array[v_owner_user, ma.matrix_user]) as u;
  if v_joined_distinct is distinct from v_expected then
    raise exception 'matrix_denied';
  end if;

  -- Suppress duplicates: refuse if already greeted via first-run record, DM room, or legacy welcome.
  if dm.greeting_state = 'published'
    or exists (
      select 1 from atum_private.company_owner_first_run_records fr
      where fr.company_id = i.company_id
        and fr.owner_principal = i.target_owner_principal
        and fr.membership_incarnation = dm.membership_incarnation
    )
    or exists (
      select 1 from atum_private.company_onboarding_welcomes lw
      where lw.company = i.company_id and lw.state = 'published'
    ) then
    raise exception 'matrix_request_conflict' using errcode = 'PT409', detail = 'duplicate_greeting';
  end if;

  -- 0672 reserve takes the DM FOR SHARE before this same per-room lock.
  -- A turn admitted first owns the room until it closes. Leave its event untouched.
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'company-turn-reserve:' || i.agent_principal::text || ':' || dm.room_id, 655));
  select pg_catalog.count(*)::integer into v_early_turns
  from atum_private.company_turns t
  where t.company = i.company_id and t.agent = i.agent_principal
    and t.audience = 'member' and t.member = i.target_owner_principal
    and t.room = dm.room_id;
  if exists (select 1 from atum_private.company_turns t
      where t.agent = i.agent_principal and t.room = dm.room_id
        and (t.state = 'open' or (t.disposition in ('reply', 'notice')
          and t.window_expires_at > pg_catalog.clock_timestamp()))) then
    raise exception 'matrix_request_conflict' using errcode = 'PT409', detail = 'early_turn_in_progress';
  end if;

  -- Immutability check when re-entering publishing during recovery.
  if i.payload_body is not null and (i.payload_body <> p_payload_body or i.payload_sha256 <> p_payload_sha256) then
    raise exception 'matrix_request_conflict' using errcode = 'PT409', detail = 'payload_immutable';
  end if;
  if i.room_id is not null and i.room_id <> p_room_id then
    raise exception 'matrix_request_conflict' using errcode = 'PT409', detail = 'room_mismatch';
  end if;

  update atum_private.company_owner_dm_onboarding_intents
    set state = 'publishing',
        room_key = dm.id,
        room_id = dm.room_id,
        target_membership_incarnation = dm.membership_incarnation,
        payload_body = coalesce(payload_body, p_payload_body),
        payload_sha256 = coalesce(payload_sha256, p_payload_sha256),
        send_started_at = coalesce(send_started_at, v_now),
        last_error = null
  where id = i.id
  returning * into i;

  if dm.greeting_state = 'pending' then
    update atum_private.company_agent_rooms
      set greeting_state = 'publishing', updated_at = v_now
    where id = dm.id;
  end if;

  return pg_catalog.jsonb_build_object(
    'schemaVersion', 1,
    'intentId', i.id,
    'state', i.state,
    'transactionId', i.transaction_id,
    'roomKey', i.room_key,
    'roomId', i.room_id,
    'agentUserId', ma.matrix_user,
    'ownerUserId', v_owner_user,
    'membershipIncarnation', i.target_membership_incarnation,
    'payloadSha256', i.payload_sha256,
    'earlyUserTurnCount', coalesce(v_early_turns, 0)
  );
end $$;

-- Persist completion ONLY from verified delivery readback (`p_readback_verified = true`).
-- Atomically marks intent `published`, updates DM `greeting_state = 'published'`, and records
-- the company/owner-incarnation first-run entry.
create function atum.company_owner_dm_onboarding_complete(
  p_intent_id uuid,
  p_lease_id uuid,
  p_transaction_id text,
  p_room_id text,
  p_event_id text,
  p_sender_user_id text,
  p_payload_sha256 text,
  p_readback_verified boolean
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_now timestamptz := pg_catalog.clock_timestamp();
  i atum_private.company_owner_dm_onboarding_intents;
  ma atum.matrix_agents;
begin
  if p_intent_id is null or p_lease_id is null
    or coalesce(p_transaction_id, '') !~ '^atum-cos-welcome-[a-f0-9]{32}$'
    or coalesce(p_room_id, '') !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or p_event_id is null or pg_catalog.char_length(p_event_id) not between 2 and 512 or p_event_id !~ '^\$[!-~]+$'
    or coalesce(p_sender_user_id, '') !~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$'
    or coalesce(p_payload_sha256, '') !~ '^[0-9a-f]{64}$'
    or p_readback_verified is null then
    raise exception 'matrix_invalid';
  end if;

  if p_readback_verified is not true then
    raise exception 'matrix_denied';
  end if;

  select * into i from atum_private.company_owner_dm_onboarding_intents where id = p_intent_id;
  if not found then raise exception 'matrix_not_found'; end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('company-s4-onboarding:' || i.company_id::text, 677)
  );
  select * into i from atum_private.company_owner_dm_onboarding_intents where id = p_intent_id for update;

  if i.transaction_id is distinct from p_transaction_id or i.room_id is distinct from p_room_id then
    raise exception 'matrix_denied';
  end if;

  -- Idempotent replay on already-published intent.
  if i.state = 'published' then
    if i.published_event_id = p_event_id
      and i.published_sender_user_id = p_sender_user_id
      and i.payload_sha256 = p_payload_sha256 then
      return pg_catalog.jsonb_build_object(
        'schemaVersion', 1,
        'intentId', i.id,
        'state', 'published',
        'duplicate', true,
        'eventId', i.published_event_id,
        'roomId', i.room_id,
        'membershipIncarnation', i.target_membership_incarnation
      );
    end if;
    raise exception 'matrix_request_conflict' using errcode = 'PT409';
  end if;

  if i.state <> 'publishing'
    or i.lease_id is distinct from p_lease_id
    or i.lease_expires_at <= pg_catalog.clock_timestamp()
    or i.payload_sha256 is distinct from p_payload_sha256 then
    raise exception 'matrix_denied';
  end if;

  if atum_private.company_rollout_is_held(i.company_id, i.created_by_principal)
    or atum_private.company_rollout_is_held(i.company_id, i.target_owner_principal) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;

  select * into ma from atum.matrix_agents where owner = i.company_id and principal = i.agent_principal;
  if not found or ma.matrix_user is distinct from p_sender_user_id then
    raise exception 'matrix_denied';
  end if;

  -- A readback from a former owner or a closed/replaced room is not current delivery.
  perform 1 from atum_private.company_workspaces w
    join atum_private.company_memberships m on m.company = w.principal and m.member = w.owner
    join atum.principals h on h.id = m.member and h.kind = 'human' and h.state = 'active'
    join atum_private.company_agent_rooms dm on dm.company = w.principal and dm.member = m.member
      and dm.admission_epoch = m.admission_epoch
    where w.principal = i.company_id and w.owner = i.target_owner_principal and w.retired_at is null
      and m.state = 'active' and m.admission_epoch = i.target_admission_epoch
      and dm.id = i.room_key and dm.agent = i.agent_principal and dm.executor = i.executor_id
      and dm.kind = 'dm' and dm.status = 'open' and dm.room_id = i.room_id
      and dm.membership_incarnation = i.target_membership_incarnation
      and dm.membership_incarnation = atum_private.company_agent_room_incarnation(
        i.company_id, i.target_owner_principal, i.target_admission_epoch)
    for share of w, m, h for update of dm;
  if not found then raise exception 'matrix_denied'; end if;

  update atum_private.company_owner_dm_onboarding_intents
    set state = 'published',
        published_event_id = p_event_id,
        published_sender_user_id = p_sender_user_id,
        published_at = v_now,
        readback_verified = true,
        readback_verified_at = v_now,
        lease_id = null,
        leased_by = null,
        leased_at = null,
        lease_expires_at = null,
        last_error = null
  where id = i.id
  returning * into i;

  update atum_private.company_agent_rooms
    set greeting_state = 'published', updated_at = v_now
  where id = i.room_key and kind = 'dm' and status in ('pending', 'open');

  insert into atum_private.company_owner_first_run_records(
    company_id, owner_principal, membership_incarnation, intent_id,
    room_id, greeting_event_id, locale, completed_at
  ) values (
    i.company_id, i.target_owner_principal, i.target_membership_incarnation, i.id,
    i.room_id, i.published_event_id, i.locale, v_now
  )
  on conflict (company_id, owner_principal, membership_incarnation) do nothing;

  return pg_catalog.jsonb_build_object(
    'schemaVersion', 1,
    'intentId', i.id,
    'state', 'published',
    'duplicate', false,
    'eventId', i.published_event_id,
    'roomId', i.room_id,
    'membershipIncarnation', i.target_membership_incarnation
  );
end $$;

-- Release a worker lease cleanly (`retry`, `fail`, or `suppress`).
-- When `state = 'publishing'` and outcome is `retry` or `fail`, keeps `state = 'publishing'`
-- with an expired lease so the next claim MUST run ambiguous-send recovery before retrying!
create function atum.company_owner_dm_onboarding_release(
  p_intent_id uuid,
  p_lease_id uuid,
  p_outcome text,
  p_reason text default null
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_now timestamptz := pg_catalog.clock_timestamp();
  i atum_private.company_owner_dm_onboarding_intents;
  v_reason text := nullif(pg_catalog.btrim(coalesce(p_reason, '')), '');
begin
  if p_intent_id is null or p_lease_id is null
    or coalesce(p_outcome, '') not in ('retry', 'fail', 'suppress')
    or (v_reason is not null and pg_catalog.length(v_reason) > 200) then
    raise exception 'matrix_invalid';
  end if;

  if p_outcome = 'suppress' and coalesce(v_reason, '') not in (
    'app_review_hold', 'bot_disabled', 'company_retired', 'owner_inactive',
    'duplicate_greeting', 'early_user_turn_suppressed', 'manual_suppress'
  ) then
    raise exception 'matrix_invalid';
  end if;

  select * into i from atum_private.company_owner_dm_onboarding_intents where id = p_intent_id;
  if not found then raise exception 'matrix_not_found'; end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('company-s4-onboarding:' || i.company_id::text, 677)
  );
  select * into i from atum_private.company_owner_dm_onboarding_intents where id = p_intent_id for update;

  if i.state not in ('claimed', 'publishing') or i.lease_id is distinct from p_lease_id
    or i.lease_expires_at <= pg_catalog.clock_timestamp() then
    raise exception 'matrix_denied';
  end if;

  if p_outcome = 'suppress' then
    update atum_private.company_owner_dm_onboarding_intents
      set state = 'suppressed',
          suppression_reason = v_reason,
          last_error = null,
          lease_id = null,
          leased_by = null,
          leased_at = null,
          lease_expires_at = null
    where id = i.id
    returning * into i;
  elsif i.state = 'publishing' then
    -- Preserve `publishing` state for ambiguous-send recovery; expire lease immediately.
    update atum_private.company_owner_dm_onboarding_intents
      set lease_expires_at = v_now,
          last_error = v_reason
    where id = i.id
    returning * into i;
  else
    update atum_private.company_owner_dm_onboarding_intents
      set state = case when p_outcome = 'fail' then 'failed' else 'pending' end,
          last_error = v_reason,
          lease_id = null,
          leased_by = null,
          leased_at = null,
          lease_expires_at = null
    where id = i.id
    returning * into i;
  end if;

  return pg_catalog.jsonb_build_object(
    'schemaVersion', 1,
    'intentId', i.id,
    'state', i.state,
    'suppressionReason', i.suppression_reason,
    'lastError', i.last_error
  );
end $$;

-- Read-only onboarding convergence projection for updated clients.
-- Never mutates state, never leaks owner DM rooms to non-owners, and keeps 1.1/1.3/1.12 untouched.
create function atum.company_owner_dm_onboarding_status(
  p_actor uuid,
  p_company uuid
) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  w atum_private.company_workspaces;
  cm atum_private.company_memberships;
  i atum_private.company_owner_dm_onboarding_intents;
  ad atum_private.company_s2_adoptions;
  dm atum_private.company_agent_rooms;
  ai atum_private.company_ai_agents;
  ma atum.matrix_agents;
  v_held boolean;
  v_is_owner boolean;
  v_first_run boolean := false;
  v_member_count integer := 1;
  v_base_mac_ready boolean := false;
  v_wallet_balance bigint := 0;
  v_convergence text;
begin
  if p_actor is null or p_company is null then
    raise exception 'matrix_invalid';
  end if;

  select * into w from atum_private.company_workspaces where principal = p_company and retired_at is null;
  if not found then raise exception 'matrix_denied'; end if;

  select cm_row.* into cm
  from atum_private.company_memberships cm_row
  join atum.principals h on h.id = cm_row.member and h.kind = 'human' and h.state = 'active'
  where cm_row.company = p_company and cm_row.member = p_actor and cm_row.state = 'active';
  if not found then raise exception 'matrix_denied'; end if;

  v_held := atum_private.company_rollout_is_held(p_company, p_actor)
    or atum_private.company_rollout_is_held(p_company, w.owner);
  v_is_owner := (w.owner = p_actor);
  if not v_is_owner then raise exception 'matrix_denied'; end if;

  select * into ai from atum_private.company_ai_agents where company = p_company;
  select * into ma from atum.matrix_agents where owner = p_company and principal = ai.agent;

  -- Held owners retain the predecessor path.
  if v_held then
    return pg_catalog.jsonb_build_object(
      'schemaVersion', 1,
      'companyId', p_company,
      'eligible', false,
      'held', v_held,
      'isOwner', v_is_owner,
      'convergenceState', case when v_held then 'held_legacy' else 'not_applicable' end,
      'intentState', null,
      'adoptionState', null,
      'dmState', null,
      'roomId', null,
      'agentUserId', ma.matrix_user,
      'agentDisplayName', atum_private.company_cos_name(p_company),
      'greetingState', null,
      'firstRunCompleted', false,
      'canRetry', false,
      'setupHints', null
    );
  end if;

  select * into i from atum_private.company_owner_dm_onboarding_intents where company_id = p_company
    and target_owner_principal = p_actor and target_admission_epoch = cm.admission_epoch;
  select * into ad from atum_private.company_s2_adoptions where company = p_company;

  if ai.agent is not null then
    select * into dm
    from atum_private.company_agent_rooms
    where company = p_company and agent = ai.agent and kind = 'dm'
      and member = p_actor and admission_epoch = cm.admission_epoch
      and membership_incarnation = atum_private.company_agent_room_incarnation(p_company, p_actor, cm.admission_epoch)
      and status in ('pending', 'open')
    limit 1;
  end if;

  if dm.membership_incarnation is not null then
    select exists (
      select 1 from atum_private.company_owner_first_run_records fr
      where fr.company_id = p_company
        and fr.owner_principal = p_actor
        and fr.membership_incarnation = dm.membership_incarnation
    ) into v_first_run;
  end if;

  select pg_catalog.count(*)::integer into v_member_count
  from atum_private.company_memberships m
  where m.company = p_company and m.state = 'active';

  if pg_catalog.to_regclass('atum_private.company_base_macs') is not null then
    execute 'select exists (select 1 from atum_private.company_base_macs where company_id = $1 and state = ''active'' and expires_at > pg_catalog.clock_timestamp())'
      into v_base_mac_ready using p_company;
  end if;
  v_wallet_balance := atum_private.company_s4_wallet_available(p_company);

  v_convergence := case
    when dm.status = 'open' and dm.room_id is not null and (v_first_run or dm.greeting_state = 'published') then 'ready'
    when dm.status = 'open' and dm.room_id is not null then 'room_ready_greeting_pending'
    when i.state = 'failed' then 'retry_required'
    when i.state in ('pending', 'claimed', 'publishing') or dm.status = 'pending' then 'preparing'
    when i.state = 'suppressed' then 'suppressed'
    when atum_private.company_s4_onboarding_eligible_create(p_company) then 'preparing'
    else 'not_applicable'
  end;

  return pg_catalog.jsonb_build_object(
    'schemaVersion', 1,
    'companyId', p_company,
    'eligible', (i.id is not null or atum_private.company_s4_onboarding_eligible_create(p_company)),
    'held', false,
    'isOwner', true,
    'convergenceState', v_convergence,
    'intentState', i.state,
    'adoptionState', coalesce(ad.state, 'unplanned'),
    'dmState', coalesce(dm.status, 'uncreated'),
    'roomId', dm.room_id,
    'agentUserId', ma.matrix_user,
    'agentDisplayName', atum_private.company_cos_name(p_company),
    'greetingState', coalesce(dm.greeting_state, case when i.state = 'published' then 'published' when i.state = 'publishing' then 'publishing' else 'pending' end),
    'firstRunCompleted', v_first_run,
    'canRetry', (coalesce(i.state = 'failed', false) or (i.id is null and atum_private.company_s4_onboarding_eligible_create(p_company))),
    'setupHints', pg_catalog.jsonb_build_object(
      'memberCount', coalesce(v_member_count, 1),
      'needsInvites', (coalesce(v_member_count, 1) <= 1),
      'baseMacReady', coalesce(v_base_mac_ready, false),
      'funded', (v_wallet_balance > 0)
    )
  );
end $$;

-- Owner-triggered post-create onboarding retry ONLY (never re-creates the company, never touches held scopes).
create function atum.company_owner_dm_onboarding_retry(
  p_actor uuid,
  p_company uuid,
  p_request_id uuid
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  w atum_private.company_workspaces;
  cm atum_private.company_memberships;
  i atum_private.company_owner_dm_onboarding_intents;
  v_default_channel uuid;
begin
  if p_actor is null or p_company is null or p_request_id is null then
    raise exception 'matrix_invalid';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('company-s4-onboarding:' || p_company::text, 677)
  );

  select * into w from atum_private.company_workspaces where principal = p_company and retired_at is null for share;
  if not found or w.owner is distinct from p_actor then
    raise exception 'matrix_denied';
  end if;

  if atum_private.company_rollout_is_held(p_company, p_actor)
    or atum_private.company_rollout_is_held(p_company, w.created_by) then
    raise exception 'company_rollout_held' using errcode = '55000', detail = 'app_review_hold';
  end if;

  select cm_row.* into cm
  from atum_private.company_memberships cm_row
  join atum.principals h on h.id = cm_row.member and h.kind = 'human' and h.state = 'active'
  where cm_row.company = p_company and cm_row.member = p_actor
    and cm_row.state = 'active' and cm_row.admission_epoch > 0 for share of cm_row, h;
  if not found then
    raise exception 'matrix_denied';
  end if;

  select * into i from atum_private.company_owner_dm_onboarding_intents where company_id = p_company for update;
  if found then
    if i.state = 'failed' then
      update atum_private.company_owner_dm_onboarding_intents
        set state = 'pending',
            last_error = null,
            target_owner_principal = cm.member,
            target_admission_epoch = cm.admission_epoch,
            room_key = null, room_id = null, target_membership_incarnation = null
      where id = i.id;
    end if;
  elsif atum_private.company_s4_onboarding_eligible_create(p_company) then
    select ch.id into v_default_channel
    from atum_private.company_channels ch
    where ch.company = p_company and ch.system_key = 'default';
    if v_default_channel is not null then
      perform atum_private.company_s4_enqueue_owner_dm_intent(p_company, v_default_channel);
    end if;
  else
    raise exception 'matrix_denied';
  end if;

  return atum.company_owner_dm_onboarding_status(p_actor, p_company);
end $$;

-- Closed controller dispatcher authenticating trusted cloud controller credentials before invoking S4 worker RPCs.
create function atum.company_owner_dm_onboarding_controller(
  p_controller uuid,
  p_credential_digest text,
  p_operation text,
  p_args jsonb
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_company uuid;
  v_intent_id uuid;
  v_joined text[];
begin
  if p_controller is null
    or coalesce(p_credential_digest, '') !~ '^[0-9a-f]{64}$'
    or p_operation is null
    or p_args is null or pg_catalog.jsonb_typeof(p_args) <> 'object' then
    raise exception 'matrix_invalid';
  end if;

  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'matrix_denied';
  end if;

  case p_operation
    when 'reconcile' then
      if (p_args - array['limit']) <> '{}'::jsonb then
        raise exception 'matrix_invalid';
      end if;
      return atum.company_s4_onboarding_reconcile(
        coalesce((p_args->>'limit')::integer, 100), p_controller
      );

    when 'claim' then
      if (p_args - array['limit', 'leaseSeconds', 'companyId']) <> '{}'::jsonb then
        raise exception 'matrix_invalid';
      end if;
      v_company := case when p_args ? 'companyId' and p_args->'companyId' <> 'null'::jsonb
        then (p_args->>'companyId')::uuid else null end;
      if v_company is not null and not exists (
        select 1 from atum_private.company_ai_identity_jobs j
        where j.company = v_company and j.controller = p_controller
      ) then
        raise exception 'matrix_denied';
      end if;
      return atum.company_owner_dm_onboarding_claim(
        'controller:' || p_controller::text,
        coalesce((p_args->>'limit')::integer, 20),
        coalesce((p_args->>'leaseSeconds')::integer, 60),
        v_company,
        p_controller
      );

    when 'mark_publishing' then
      if (p_args - array['intentId', 'leaseId', 'roomKey', 'roomId', 'payloadBody', 'payloadSha256', 'joinedUserIds']) <> '{}'::jsonb
        or not (p_args ?& array['intentId', 'leaseId', 'roomKey', 'roomId', 'payloadBody', 'payloadSha256', 'joinedUserIds']) then
        raise exception 'matrix_invalid';
      end if;
      v_intent_id := (p_args->>'intentId')::uuid;
      if not exists (
        select 1 from atum_private.company_owner_dm_onboarding_intents i
        join atum_private.company_ai_identity_jobs j on j.company = i.company_id
        where i.id = v_intent_id and j.controller = p_controller
      ) then
        raise exception 'matrix_denied';
      end if;
      if pg_catalog.jsonb_typeof(p_args->'joinedUserIds') <> 'array' then
        raise exception 'matrix_invalid';
      end if;
      select coalesce(pg_catalog.array_agg(e.v), '{}'::text[]) into v_joined
        from pg_catalog.jsonb_array_elements_text(p_args->'joinedUserIds') e(v);
      return atum.company_owner_dm_onboarding_mark_publishing(
        v_intent_id,
        (p_args->>'leaseId')::uuid,
        (p_args->>'roomKey')::uuid,
        p_args->>'roomId',
        p_args->>'payloadBody',
        p_args->>'payloadSha256',
        v_joined
      );

    when 'complete' then
      if (p_args - array['intentId', 'leaseId', 'transactionId', 'roomId', 'eventId', 'senderUserId', 'payloadSha256', 'readbackVerified']) <> '{}'::jsonb
        or not (p_args ?& array['intentId', 'leaseId', 'transactionId', 'roomId', 'eventId', 'senderUserId', 'payloadSha256', 'readbackVerified']) then
        raise exception 'matrix_invalid';
      end if;
      v_intent_id := (p_args->>'intentId')::uuid;
      if not exists (
        select 1 from atum_private.company_owner_dm_onboarding_intents i
        join atum_private.company_ai_identity_jobs j on j.company = i.company_id
        where i.id = v_intent_id and j.controller = p_controller
      ) then
        raise exception 'matrix_denied';
      end if;
      return atum.company_owner_dm_onboarding_complete(
        v_intent_id,
        (p_args->>'leaseId')::uuid,
        p_args->>'transactionId',
        p_args->>'roomId',
        p_args->>'eventId',
        p_args->>'senderUserId',
        p_args->>'payloadSha256',
        (p_args->>'readbackVerified')::boolean
      );

    when 'release' then
      if (p_args - array['intentId', 'leaseId', 'outcome', 'reason']) <> '{}'::jsonb
        or not (p_args ?& array['intentId', 'leaseId', 'outcome']) then
        raise exception 'matrix_invalid';
      end if;
      v_intent_id := (p_args->>'intentId')::uuid;
      if not exists (
        select 1 from atum_private.company_owner_dm_onboarding_intents i
        join atum_private.company_ai_identity_jobs j on j.company = i.company_id
        where i.id = v_intent_id and j.controller = p_controller
      ) then
        raise exception 'matrix_denied';
      end if;
      return atum.company_owner_dm_onboarding_release(
        v_intent_id,
        (p_args->>'leaseId')::uuid,
        p_args->>'outcome',
        p_args->>'reason'
      );

    else
      raise exception 'matrix_invalid';
  end case;
end $$;

-- ── 7. Grants & Predecessor Ledger Finalization ──────────────────────────────────────────────

do $grants$
declare
  f record;
begin
  for f in
    select p.oid::regprocedure::text as sig, n.nspname
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    where p.oid in (
      'atum_private.company_s4_ts(timestamptz)'::regprocedure,
      'atum_private.company_s4_onboarding_eligible_create(uuid)'::regprocedure,
      'atum_private.company_s4_wallet_available(uuid)'::regprocedure,
      'atum_private.company_s4_owner_matrix_user(uuid,uuid)'::regprocedure,
      'atum_private.company_s4_enqueue_owner_dm_intent(uuid,uuid)'::regprocedure,
      'atum_private.company_onboarding_channel_insert()'::regprocedure,
      'atum_private.company_owner_dm_onboarding_guard()'::regprocedure,
      'atum_private.company_owner_dm_onboarding_on_bot_disable()'::regprocedure,
      'atum_private.company_owner_dm_onboarding_on_workspace_retire()'::regprocedure,
      'atum.company_s4_onboarding_rollout_set(boolean,text,timestamptz)'::regprocedure,
      'atum.company_s4_onboarding_reconcile(integer,uuid)'::regprocedure,
      'atum.company_owner_dm_onboarding_claim(text,integer,integer,uuid,uuid)'::regprocedure,
      'atum.company_owner_dm_onboarding_mark_publishing(uuid,uuid,uuid,text,text,text,text[])'::regprocedure,
      'atum.company_owner_dm_onboarding_complete(uuid,uuid,text,text,text,text,text,boolean)'::regprocedure,
      'atum.company_owner_dm_onboarding_release(uuid,uuid,text,text)'::regprocedure,
      'atum.company_owner_dm_onboarding_status(uuid,uuid)'::regprocedure,
      'atum.company_owner_dm_onboarding_retry(uuid,uuid,uuid)'::regprocedure,
      'atum.company_owner_dm_onboarding_controller(uuid,text,text,jsonb)'::regprocedure
    )
  loop
    execute 'revoke all on function ' || f.sig
      || ' from public, anon, authenticated, service_role, ledger_service, '
      || 'atum_drive_ingress, atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner';
    if f.nspname = 'atum' then
      execute 'grant execute on function ' || f.sig || ' to service_role';
    end if;
  end loop;
end $grants$;

update atum_private.company_s4_onboarding_predecessors p
  set installed_md5 = (select pg_catalog.md5(prosrc) from pg_catalog.pg_proc where oid = pg_catalog.to_regprocedure(p.signature))
where installed_md5 is null;

notify pgrst, 'reload schema';
commit;
