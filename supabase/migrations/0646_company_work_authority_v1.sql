-- REQ-SPACE-WORK-SPLIT-01 Phase 2 · Wave P1 — shared company `T3 Work` authority (atum.company-work/1).
-- Plan Rev 4 + §20 Amendments R4-1 (unresolved custody per home, discharge on confirmed erase) and
-- R4-2 (work_floor_read exempt from company rollout and entitlement). Frozen packs:
-- spec/company-work/v1, spec/work-route/v1.8, spec/mobile-native-api/v1.7.
-- Gate G-ACP: HOLD AllowOnce. `AllowOnce` and `Answer` are refused `kind_not_enabled`; `approve` is stored and
-- grants the same actions as `reply`.
--
-- The migration installs two rollback units:
--   Unit 2 (Personal acceptance floor): two work_routes columns, work_floor_read, and one guard call in the three
--     Work writers and MCP set. It reaches the company-host predicate through to_regprocedure, so it keeps working
--     after Unit 1 is dropped. Rollback: supabase/rollbacks/0646_company_work_personal_floor_v1.down.sql.
--   Unit 1 (company Work): every company_work_* object, both scheduled jobs, the two stale-job exclusions and the
--     S10 erase hook. Rollback: supabase/rollbacks/0646_company_work_authority_v1.down.sql (run first).
--
-- Standing rule 1 (client-trust invariant): every table is atum_private with RLS on and no grants. Actor, role,
-- authority, client kind, epochs, generations, states and every authoritative time are written by SECURITY DEFINER
-- functions from the authenticated principal, verified key IDs, the roster and the server clock. A host-reported
-- time is stored as reported and never becomes an authoritative time.
-- Standing rule 2: a run grant is 32 fresh random bytes on every delivery. Only its digest is stored.
--
-- Callers pass facts the Shell has already verified: `p_verified_key_id` is the key ID of the registered key that
-- verified the request signature. SQL re-checks that the device row still shows that key ID and epoch.
-- Refusals are returned as {"ok": false, "error": "<code>"} so state written before the refusal commits
-- (a refused ticket stays refused). Malformed input raises matrix_invalid.
begin;
set local lock_timeout = '5s';

-- ── 0. Predecessors ──────────────────────────────────────────────────────────────────────────────────────────────

do $$
declare
  r record;
  v_md5 text;
begin
  if to_regclass('atum_private.work_phone_company_hosts') is null
    or to_regclass('atum_private.work_phone_company_claims') is null
    or to_regclass('atum_private.work_phones') is null then
    raise exception '0646 predecessor missing: 0641 (work phone authority) is required';
  end if;
  if to_regclass('atum_private.company_work_designations') is not null
    or exists (select 1 from information_schema.columns where table_schema = 'atum_private'
      and table_name = 'work_routes' and column_name = 'personal_floor_epoch') then
    raise exception '0646 is already installed';
  end if;
  for r in select * from (values
    ('atum.device_service_work_enroll(uuid,jsonb)', '0a353cbcc93165ad852070dd6189bd86'),
    ('atum.device_service_work_mac_event(uuid,jsonb)', '75293660d56f25da7e04a3eb02d041d5'),
    ('atum.device_service_work_grant_carry(uuid,jsonb,text,integer)', '796bce1362169c8b5e9c011f60e312f9'),
    ('atum.device_service_work_t3_mcp_set(uuid,uuid,text,text,integer,bigint)', '459ecff1b51d8a0b65ed5102e7a7b1d1'),
    ('ledger.release_stale_holds(interval,integer)', '7b4987ab7aad4bfbb82a52a4c6113d2f'),
    ('ledger.settle_stale_usage_hold(interval)', '81afd1d774c2be6afd0e178433b296d9'),
    ('atum_private.account_deletion_erase_principal(uuid,uuid,text)', '7e00a12a27c4b51413d28bd76ca7ef70')
  ) t(signature, expected_md5) loop
    select md5(p.prosrc) into v_md5 from pg_proc p where p.oid = to_regprocedure(r.signature);
    if v_md5 is distinct from r.expected_md5 then
      raise exception '0646 predecessor drift on % (expected %, got %)', r.signature, r.expected_md5, coalesce(v_md5, '<missing>');
    end if;
  end loop;
end $$;

-- ════════════════════════════════════════════════════════════════════════════════════════════════════════════════
-- UNIT 2 · Personal acceptance floor (§4.4)
-- ════════════════════════════════════════════════════════════════════════════════════════════════════════════════

-- The floor is set when a device is designated a company host, is never lowered and is never cleared.
alter table atum_private.work_routes
  add column personal_floor_epoch integer,
  add column personal_floor_at timestamptz,
  add constraint work_routes_personal_floor_epoch_check check (personal_floor_epoch >= 2),
  add constraint work_routes_personal_floor_pair check ((personal_floor_epoch is null) = (personal_floor_at is null));

-- Predecessor bodies of the four guarded writers, restored byte for byte by the Unit 2 rollback.
create table atum_private.work_floor_predecessors (
  name text primary key,
  signature text not null,
  ddl text not null,
  body_md5 text not null check (body_md5 ~ '^[0-9a-f]{32}$')
);
alter table atum_private.work_floor_predecessors enable row level security;
revoke all on atum_private.work_floor_predecessors
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress, atum_ratelimit_preparer;

-- B1 without a schema dependency: false when Unit 1 is not installed.
create function atum_private.work_floor_company_host(p_device uuid) returns boolean
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare v_host boolean;
begin
  if to_regprocedure('atum_private.work_device_company_host(uuid)') is null then return false; end if;
  execute 'select atum_private.work_device_company_host($1)' into v_host using p_device;
  return coalesce(v_host, false);
end $$;

-- One check for enrol, the open kinds of the Mac event writer, grant carry and MCP set, called after the device-row
-- lock. A company host is refused `company_host`. A route with a floor needs an acceptance at or above it: a route
-- counter that advanced proves nothing. Metadata-only enrolment (no workGrant) is exempt and reopens nothing.
-- The refusal keeps the legacy message and detail (`stale_epoch` or `route_closed`); the hint carries the minimum
-- for a caller that sent `Atum-Work-Floor: 1`.
create function atum_private.work_floor_guard(p_device uuid, p_mode text, p_grant_epoch integer, p_accepted_ms bigint)
returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_floor integer;
  v_floor_at timestamptz;
  v_grant integer;
  v_hint text;
begin
  if atum_private.work_floor_company_host(p_device) then
    raise exception 'matrix_denied' using detail = 'company_host';
  end if;
  select personal_floor_epoch, personal_floor_at, grant_epoch into v_floor, v_floor_at, v_grant
    from atum_private.work_routes where device_service_id = p_device;
  if v_floor is null then return; end if;
  v_hint := 'fresh_acceptance_required:' || v_floor::text;
  if p_mode = 'enroll' then
    if p_grant_epoch is null then return; end if;
    if p_grant_epoch < v_floor or p_accepted_ms is null
      or p_accepted_ms <= floor(extract(epoch from v_floor_at) * 1000) then
      raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'stale_epoch', hint = v_hint;
    end if;
    return;
  end if;
  if v_grant is null or v_grant < v_floor then
    if p_mode = 'open' then
      raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'stale_epoch', hint = v_hint;
    end if;
    raise exception 'matrix_denied' using detail = 'route_closed', hint = v_hint;
  end if;
end $$;

-- Personal floor read (§4.4, R4-2). It needs only the owner's own device. It reads no company setting, rollout
-- flag or entitlement, and it answers whether or not the optional Work block exists.
create function atum.work_floor_read(p_owner uuid, p_device_service uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.device_services;
  w atum_private.work_routes;
  v_route boolean;
  v_host boolean;
begin
  if p_owner is null or p_device_service is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  select * into d from atum_private.device_services
    where device_service_id = p_device_service and owner_principal = p_owner;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into w from atum_private.work_routes where device_service_id = d.device_service_id;
  v_route := found;
  v_host := atum_private.work_floor_company_host(d.device_service_id);
  return jsonb_build_object(
    'deviceServiceId', d.device_service_id,
    'routeEpoch', coalesce(w.route_epoch, 1),
    'minimumAcceptanceEpoch', w.personal_floor_epoch,
    'acceptance', case when v_route and not v_host and w.grant_epoch is not null
        and (w.personal_floor_epoch is null or w.grant_epoch >= w.personal_floor_epoch)
      then 'current' else 'none' end,
    'cutoffPending', coalesce(w.head_seq > w.applied_seq, false),
    'companyHost', v_host);
end $$;

-- Guarded marker-replaces: each predecessor is stored, its marker is asserted exactly once, and one call is added.
do $$
declare
  r record;
  v_body text;
begin
  for r in select * from (values
    ('enroll', 'atum.device_service_work_enroll(uuid,jsonb)',
      E'  select * into w from atum_private.work_routes where device_service_id=d.device_service_id for update;',
      E'\n  perform atum_private.work_floor_guard(d.device_service_id,''enroll'',v_grant_epoch,v_accepted);'),
    ('mac_event', 'atum.device_service_work_mac_event(uuid,jsonb)',
      E'  if not found then raise exception ''matrix_not_found'' using detail=''not_enrolled''; end if;',
      E'\n  if v_kind in (''route_opened'',''agent_opened'') then perform atum_private.work_floor_guard(d.device_service_id,''open'',null,null); end if;'),
    ('grant_carry', 'atum.device_service_work_grant_carry(uuid,jsonb,text,integer)',
      E'  if not found then raise exception ''matrix_not_found'' using detail=''not_enrolled''; end if;',
      E'\n  perform atum_private.work_floor_guard(d.device_service_id,''carry'',null,null);'),
    ('t3_mcp_set', 'atum.device_service_work_t3_mcp_set(uuid,uuid,text,text,integer,bigint)',
      E'  if atum_private.work_t3_mcp_lock_device(p_owner, p_device_service) <> ''active'' then\n    raise exception ''matrix_denied'' using detail = ''revoked'';\n  end if;',
      E'\n  perform atum_private.work_floor_guard(p_device_service,''mcp'',null,null);')
  ) t(name, signature, marker, injection) loop
    select pg_get_functiondef(p.oid) into v_body from pg_proc p where p.oid = to_regprocedure(r.signature);
    if position('work_floor_guard' in v_body) > 0 then
      raise exception '0646 floor guard already present in %', r.signature;
    end if;
    if length(v_body) - length(replace(v_body, r.marker, '')) <> length(r.marker) then
      raise exception '0646 marker drift in %', r.signature;
    end if;
    insert into atum_private.work_floor_predecessors(name, signature, ddl, body_md5)
      select r.name, r.signature, v_body, md5(p.prosrc) from pg_proc p where p.oid = to_regprocedure(r.signature);
    execute replace(v_body, r.marker, r.marker || r.injection);
  end loop;
end $$;

revoke all on function
  atum_private.work_floor_company_host(uuid),
  atum_private.work_floor_guard(uuid, text, integer, bigint)
from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress, atum_ratelimit_preparer;
revoke all on function atum.work_floor_read(uuid, uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress, atum_ratelimit_preparer;
grant execute on function atum.work_floor_read(uuid, uuid) to service_role;

-- ════════════════════════════════════════════════════════════════════════════════════════════════════════════════
-- UNIT 1 · company Work (§4–§9, §10.1)
-- ════════════════════════════════════════════════════════════════════════════════════════════════════════════════

-- ── 1. Tables ────────────────────────────────────────────────────────────────────────────────────────────────────

-- Predecessor bodies of the two stale jobs and the S10 erase function, for the Unit 1 rollback.
create table atum_private.company_work_predecessors (
  name text primary key,
  signature text not null,
  ddl text not null,
  body_md5 text not null check (body_md5 ~ '^[0-9a-f]{32}$')
);

-- The Work switch (§7.1). No row is off. `designation_epoch_seq` is the company's authority-epoch counter.
create table atum_private.company_work_settings (
  company uuid primary key references atum_private.company_workspaces(principal) on delete restrict,
  enabled boolean not null,
  revision bigint not null default 1 check (revision >= 1),
  designation_epoch_seq bigint not null default 0 check (designation_epoch_seq >= 0),
  set_by uuid references atum.principals(id) on delete set null,
  set_at timestamptz not null default clock_timestamp()
);

-- The designation is the binding (§4.2): one host, one company project, one audience. `id` and `home_id` never
-- change; `designation_epoch` rises on every resume; `agen` is the designation-local fence generation (§6.5).
-- `transition` is the designation epoch under which the home last left `active`.
create table atum_private.company_work_designations (
  id uuid primary key default gen_random_uuid(),
  home_id uuid not null unique,
  company uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  company_project uuid not null,
  device_service_id uuid references atum_private.device_services(device_service_id) on delete set null,
  enrollment_epoch integer check (enrollment_epoch >= 1),
  custodian uuid references atum.principals(id) on delete set null,
  designation_epoch bigint not null check (designation_epoch >= 1),
  agen bigint not null default 1 check (agen >= 0),
  environment_id uuid not null,
  environment_key_sha256 text not null check (environment_key_sha256 ~ '^[0-9a-f]{64}$'),
  work_project_id text not null check (length(work_project_id) between 1 and 256 and work_project_id ~ '^[A-Za-z0-9:._-]+$'),
  workspace_digest text not null check (workspace_digest ~ '^[0-9a-f]{64}$'),
  root_digest text not null check (root_digest ~ '^[0-9a-f]{64}$'),
  custody_attestation text not null check (custody_attestation = 'dedicated_account_single_project'),
  member_authority text not null default 'reply' check (member_authority in ('read', 'reply', 'approve')),
  state text not null check (state in ('active', 'suspended', 'released', 'abandoned', 'erased')),
  suspend_reason text check (suspend_reason in ('work_off', 'custodian_lost', 'company_closed')),
  transition bigint check (transition >= 1),
  erase_authorized_at timestamptz,
  link_epoch bigint not null default 0 check (link_epoch >= 0),
  last_sync_at timestamptz,
  head_seq bigint not null default 0 check (head_seq >= 0),
  applied_seq bigint not null default 0 check (applied_seq >= 0),
  designated_by uuid references atum.principals(id) on delete set null,
  designated_at timestamptz not null default clock_timestamp(),
  member_authority_set_by uuid references atum.principals(id) on delete set null,
  member_authority_set_at timestamptz,
  released_by uuid references atum.principals(id) on delete set null,
  released_at timestamptz,
  erase_requested_by uuid references atum.principals(id) on delete set null,
  abandoned_at timestamptz,
  erased_at timestamptz,
  updated_at timestamptz not null default clock_timestamp(),
  foreign key (company, company_project) references atum_private.company_projects(company, id) on delete restrict,
  check ((state = 'suspended') = (suspend_reason is not null)),
  check (state = 'active' or transition is not null),
  -- A home with an authorised erase is never active (§4.2, Astra R3 P0).
  check (state <> 'active' or erase_authorized_at is null),
  check (applied_seq <= head_seq)
);
-- One row per device in any state but `erased`; `abandoned` keeps the device excluded.
create unique index company_work_designations_device
  on atum_private.company_work_designations(device_service_id) where state <> 'erased';
-- One row per company project and, as the v1 cap (OD-16), one per company. `abandoned` frees both.
create unique index company_work_designations_project
  on atum_private.company_work_designations(company, company_project) where state in ('active', 'suspended', 'released');
create unique index company_work_designations_company
  on atum_private.company_work_designations(company) where state in ('active', 'suspended', 'released');

-- Append-only history: event type, epoch, time and the actor's role. No person and no device (§9.4).
create table atum_private.company_work_designation_events (
  id bigint generated always as identity primary key,
  designation uuid not null references atum_private.company_work_designations(id) on delete cascade,
  event text not null check (event in ('designated', 'resumed', 'suspended_work_off', 'suspended_custodian_lost',
    'suspended_company_closed', 'released', 'erase_authorized', 'abandoned', 'erased', 'authority_set')),
  designation_epoch bigint not null check (designation_epoch >= 1),
  actor_role text not null check (actor_role in ('owner', 'admin', 'system', 'operator')),
  at timestamptz not null default clock_timestamp()
);
create index company_work_designation_events_designation
  on atum_private.company_work_designation_events(designation, id);

-- The host statement (§4.2), kept apart so it can be deleted without losing history.
create table atum_private.company_work_statements (
  designation uuid primary key references atum_private.company_work_designations(id) on delete cascade,
  designation_epoch bigint not null check (designation_epoch >= 1),
  device_service_id uuid not null,
  enrollment_epoch integer not null check (enrollment_epoch >= 1),
  link_epoch bigint not null check (link_epoch >= 1),
  environment_id uuid not null,
  environment_key_pem text not null check (
    length(environment_key_pem) between 64 and 4096
    and environment_key_pem ~ E'^-----BEGIN PUBLIC KEY-----\n[A-Za-z0-9+/=\n]+\n-----END PUBLIC KEY-----$'),
  endpoint text not null check (
    length(endpoint) between 10 and 270
    and endpoint ~ '^https://[a-z0-9][a-z0-9.-]{0,251}[a-z0-9](:[0-9]{1,5})?$'),
  statement jsonb not null check (jsonb_typeof(statement) = 'object'),
  signature text not null check (signature ~ '^[A-Za-z0-9_-]{86}$'),
  environment_signature text not null check (environment_signature ~ '^[A-Za-z0-9_-]{86}$'),
  issued_at_ms bigint not null check (issued_at_ms between 0 and 9007199254740991),
  expires_at_ms bigint not null check (expires_at_ms > issued_at_ms and expires_at_ms - issued_at_ms <= 900000),
  recorded_at timestamptz not null default clock_timestamp()
);

-- The action ledger (§6.6): one row per ticket. No text, command or path. Every bound field is written at issue
-- and never changed; S10 nulls the person and client references.
create table atum_private.company_work_actions (
  ticket_id uuid primary key default gen_random_uuid(),
  company uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  designation uuid not null references atum_private.company_work_designations(id) on delete restrict,
  designation_epoch bigint not null,
  agen bigint not null,
  cgen bigint not null,
  inc bigint not null,
  host_device uuid, -- Scrubbed by S10 even when the action was issued by a different person.
  host_epoch integer not null,
  link_epoch bigint not null,
  environment_id uuid not null,
  kind text not null check (kind in ('Reply', 'Deny', 'Stop')),
  action_id uuid not null,
  client_id uuid,
  client_epoch integer not null,
  client_key_id text,
  client_kind text not null check (client_kind in ('desktop', 'ios')),
  key_purpose text not null check (key_purpose = 'identity'),
  actor uuid references atum.principals(id) on delete set null,
  actor_ref text,
  actor_erased boolean not null default false,
  role text not null check (role in ('owner', 'admin', 'member')),
  authority text not null check (authority in ('reply', 'approve')),
  thread text not null check (length(thread) between 1 and 256 and thread ~ '^[A-Za-z0-9:._-]+$'),
  request text check (length(request) between 1 and 256 and request ~ '^[A-Za-z0-9:._-]+$'),
  run text check (length(run) between 1 and 256 and run ~ '^[A-Za-z0-9:._-]+$'),
  message_id uuid,
  digest text not null check (digest ~ '^[0-9a-f]{64}$'),
  action_iat bigint not null,
  state text not null default 'issued' check (state in ('issued', 'redeemed', 'abandoned', 'refused', 'void', 'expired')),
  state_reason text,
  issued_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  redeemed_at timestamptz,
  settled_at timestamptz,
  host_reported_outcome text check (host_reported_outcome in
    ('started', 'queued', 'denied', 'stopped', 'already_resolved', 'not_executed', 'failed', 'unknown')),
  host_reported_at timestamptz,
  check (actor_erased = (actor_ref is null)),
  check ((kind = 'Reply') = (message_id is not null)),
  check ((kind = 'Deny') = (request is not null)),
  check ((kind = 'Stop') = (run is not null))
);
create unique index company_work_actions_client_action
  on atum_private.company_work_actions(client_id, action_id);
create index company_work_actions_designation on atum_private.company_work_actions(designation, state);
create index company_work_actions_thread on atum_private.company_work_actions(company, thread, issued_at);
create index company_work_actions_actor on atum_private.company_work_actions(actor) where actor is not null;
create index company_work_actions_client on atum_private.company_work_actions(client_id) where state = 'issued';
create index company_work_actions_issued on atum_private.company_work_actions(issued_at);

-- Run reservation (§7.3): sibling rows to cloud admission, with one hold on the company ledger per run.
-- `grant_digest` is the SHA-256 of the current grant. Digests of replaced grants are kept only to tell a
-- superseded grant from an unknown one.
create table atum_private.company_work_runs (
  id uuid primary key default gen_random_uuid(),
  company uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  designation uuid not null references atum_private.company_work_designations(id) on delete restrict,
  designation_epoch bigint not null,
  thread text not null check (length(thread) between 1 and 256 and thread ~ '^[A-Za-z0-9:._-]+$'),
  run text not null check (length(run) between 1 and 256 and run ~ '^[A-Za-z0-9:._-]+$'),
  origin_ticket uuid,
  hold uuid not null references ledger.holds(id),
  ceiling bigint not null check (ceiling between 1 and 9007199254740991),
  policy_revision bigint not null,
  switch_revision bigint not null,
  grant_digest text check (grant_digest ~ '^[0-9a-f]{64}$'),
  grant_generation integer not null default 0 check (grant_generation >= 0),
  superseded_grant_digests text[] not null default '{}',
  state text not null default 'open' check (state in ('open', 'closing', 'settled')),
  close_reason text,
  opened_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  call_deadline timestamptz,
  charged bigint check (charged >= 0),
  released bigint check (released >= 0),
  settle_key text,
  settle_fingerprint text,
  settle_result jsonb,
  settled_at timestamptz,
  unique (designation, run),
  check ((state = 'open') = (call_deadline is null)),
  check ((state = 'settled') = (settled_at is not null and charged is not null and released is not null
    and settle_key is not null and settle_fingerprint is not null and settle_result is not null))
);
create unique index company_work_runs_hold on atum_private.company_work_runs(hold);
create unique index company_work_runs_grant on atum_private.company_work_runs(grant_digest) where grant_digest is not null;
create index company_work_runs_company_day on atum_private.company_work_runs(company, opened_at);
create index company_work_runs_unsettled on atum_private.company_work_runs(state, expires_at) where state <> 'settled';

create table atum_private.company_work_model_calls (
  reservation uuid not null references atum_private.company_work_runs(id) on delete cascade,
  request_key text not null check (length(request_key) between 1 and 200),
  alias text not null check (length(alias) between 1 and 200),
  ceiling bigint not null check (ceiling between 1 and 9007199254740991),
  charged bigint check (charged >= 0 and charged <= ceiling),
  uncertain boolean not null default false,
  created_at timestamptz not null default clock_timestamp(),
  charged_at timestamptz,
  primary key (reservation, request_key)
);

-- A host's message stamps can outlive the 180-day tickets. Keep only the routing pair until S10 or
-- the end of the home. No action IDs, device IDs, principal IDs, timestamps or message data.
create table atum_private.company_work_host_refs (
  designation uuid not null references atum_private.company_work_designations(id) on delete cascade,
  member_ref text not null references atum_private.company_member_refs(member_ref),
  primary key (designation, member_ref)
);

-- Per-designation change sequence for the host sync (§4.5, §9.4).
create table atum_private.company_work_sync_changes (
  designation uuid not null references atum_private.company_work_designations(id) on delete cascade,
  seq bigint not null check (seq >= 1),
  kind text not null check (kind in ('authority_changed', 'member_erased')),
  member_ref text check (member_ref ~ '^[A-Za-z0-9_-]{43}$'),
  at timestamptz not null default clock_timestamp(),
  primary key (designation, seq),
  check ((kind = 'member_erased') = (member_ref is not null))
);

-- Cleanup obligations (§9.5), per home, transition and kind. No foreign keys: they outlive the company's records,
-- S10 and retention. `device_service_id` is the one device reference kept for the B1 block.
create table atum_private.company_work_cleanup_obligations (
  home_id uuid not null,
  transition bigint not null check (transition >= 1),
  kind text not null check (kind in ('seal', 'erase')),
  state text not null default 'pending' check (state in ('pending', 'claimed', 'confirmed', 'superseded')),
  designation uuid not null,
  company uuid not null,
  device_service_id uuid,
  claim_id uuid,
  claimant uuid,
  claimant_device uuid,
  claimant_epoch integer,
  claimed_at timestamptz,
  operator_claimant uuid,
  operator_claimant_device uuid,
  operator text,
  operator_authorized_at timestamptz,
  receipt_digest text check (receipt_digest ~ '^[0-9a-f]{64}$'),
  confirmed_at timestamptz,
  discharged_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  primary key (home_id, transition, kind),
  check (state <> 'claimed' or (claim_id is not null and claimant is not null and claimant_device is not null)),
  check ((state = 'confirmed') = (confirmed_at is not null))
);
create unique index company_work_cleanup_obligations_claim
  on atum_private.company_work_cleanup_obligations(claim_id) where claim_id is not null;
create index company_work_cleanup_obligations_device
  on atum_private.company_work_cleanup_obligations(device_service_id) where device_service_id is not null;

-- Signed-request nonces per signing device or phone (§6.4), unique within the 10-minute window.
create table atum_private.company_work_host_nonces (
  device_service_id uuid not null,
  nonce text not null check (nonce ~ '^[A-Za-z0-9_-]{16,128}$'),
  seen_at timestamptz not null default clock_timestamp(),
  primary key (device_service_id, nonce)
);
create index company_work_host_nonces_seen on atum_private.company_work_host_nonces(seen_at);

-- Idempotency for DesignateRequest (§4.2): the same requestId with the same bytes returns the same result.
create table atum_private.company_work_requests (
  request_id uuid primary key,
  device_service_id uuid not null,
  digest text not null check (digest ~ '^[0-9a-f]{64}$'),
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp()
);
create index company_work_requests_device on atum_private.company_work_requests(device_service_id);

do $$
declare t text;
begin
  foreach t in array array['company_work_predecessors', 'company_work_settings', 'company_work_designations',
    'company_work_designation_events', 'company_work_statements', 'company_work_actions', 'company_work_runs',
    'company_work_model_calls', 'company_work_host_refs', 'company_work_sync_changes', 'company_work_cleanup_obligations',
    'company_work_host_nonces', 'company_work_requests'] loop
    execute format('alter table atum_private.%I enable row level security', t);
    execute format('revoke all on atum_private.%I from public, anon, authenticated, service_role, ledger_service, '
      || 'atum_drive_ingress, atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner', t);
  end loop;
end $$;

-- ── 2. Internal helpers ──────────────────────────────────────────────────────────────────────────────────────────

create function atum_private.company_work_ts(p_ts timestamptz) returns text
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select to_char(p_ts at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
$$;

-- Opaque Work identifiers (thread, run, request, project): 1 to 256 of [A-Za-z0-9:._-].
create function atum_private.company_work_opaque_ok(p_id text) returns boolean
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select p_id is not null and length(p_id) between 1 and 256 and p_id ~ '^[A-Za-z0-9:._-]+$'
$$;

create function atum_private.company_work_refuse(p_code text) returns jsonb
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('ok', false, 'error', p_code)
$$;

-- The caller's company role, or null. The owner is derived from the workspace row.
create function atum_private.company_work_role(p_actor uuid, p_company uuid, p_allow_retired boolean default false)
returns text
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select case when w.owner = p_actor then 'owner' else m.role end
  from atum_private.company_workspaces w
  join atum_private.company_memberships m on m.company = w.principal and m.member = p_actor
  join atum.principals h on h.id = m.member
  where w.principal = p_company and (p_allow_retired or w.retired_at is null)
    and m.state = 'active' and h.kind = 'human' and h.state = 'active'
$$;

-- Effective authority (§5.1), the one place it is computed. `approve` grants the same actions as `reply` in v1.
create function atum_private.company_work_authority(p_actor uuid, p_designation uuid) returns text
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.company_work_designations;
  v_role text;
begin
  select * into d from atum_private.company_work_designations where id = p_designation;
  if not found or d.state <> 'active' then return null; end if;
  v_role := atum_private.company_work_role(p_actor, d.company);
  if v_role is null then return null; end if;
  if not exists (select 1 from atum_private.company_work_settings s where s.company = d.company and s.enabled) then
    return null;
  end if;
  if not exists (select 1 from atum_private.company_project_members pm
      where pm.company = d.company and pm.project = d.company_project and pm.member = p_actor) then
    return null;
  end if;
  return case when v_role in ('owner', 'admin') then 'approve' else d.member_authority end;
end $$;

-- B1 (§3, R4-1): a device is a company host while it has a designation that is not `erased`, or while a home it
-- is recorded against still has unresolved custody. Custody is resolved per home by a confirmed erase only.
create function atum_private.work_device_company_host(p_device uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select exists (select 1 from atum_private.company_work_designations d
      where d.device_service_id = p_device and d.state <> 'erased')
    or exists (select 1 from atum_private.company_work_cleanup_obligations o
      where o.device_service_id = p_device
        and not exists (select 1 from atum_private.company_work_cleanup_obligations e
          where e.home_id = o.home_id and e.kind = 'erase' and e.state = 'confirmed'))
$$;

create function atum_private.work_project_company_claim(p_device uuid, p_environment uuid, p_project text)
returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select exists (select 1 from atum_private.company_work_designations d
    where d.device_service_id = p_device and d.environment_id = p_environment
      and d.work_project_id = p_project and d.state <> 'erased')
$$;

-- RD-7 (0641) reads C1 and C3 from its own two tables. Keep them equal to B1 for one device: set while the device
-- is a company host, cleared when custody is resolved so that RD-7 needs a fresh attestation.
create function atum_private.company_work_rd7_sync(p_device uuid) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_owner uuid;
  d atum_private.company_work_designations;
begin
  if p_device is null or to_regclass('atum_private.work_phone_company_hosts') is null then return; end if;
  select owner_principal into v_owner from atum_private.device_services where device_service_id = p_device;
  if not found then return; end if;
  if atum_private.work_device_company_host(p_device) then
    select * into d from atum_private.company_work_designations
      where device_service_id = p_device and state <> 'erased';
    if found then
      insert into atum_private.work_phone_company_hosts(device_service_id, company_principal)
        values (p_device, d.company) on conflict (device_service_id) do nothing;
      insert into atum_private.work_phone_company_claims(device_service_id, environment_id, project_id, company_principal)
        values (p_device, d.environment_id, d.work_project_id, d.company)
        on conflict (device_service_id, environment_id, project_id) do nothing;
    else
      -- A prior custodian's Mac retains C1 for unresolved custody, but the project moved to the new device.
      delete from atum_private.work_phone_company_claims where device_service_id = p_device;
    end if;
    delete from atum_private.work_phone_hosts where device_service_id = p_device;
  else
    delete from atum_private.work_phone_company_claims where device_service_id = p_device;
    delete from atum_private.work_phone_company_hosts where device_service_id = p_device;
    if exists (select 1 from atum_private.work_project_classifications
        where device_service_id = p_device and basis in ('company_host', 'company_claim')) then
      delete from atum_private.work_project_classifications
        where device_service_id = p_device and basis in ('company_host', 'company_claim');
      perform atum_private.work_phone_bump_classification_gen(v_owner, p_device);
    end if;
  end if;
end $$;

-- §4.4, in the designation transaction and under the owner and device locks: the complete Personal cutoff, the
-- acceptance cleared, the durable floor, and the T3 MCP credential dropped. `route_epoch` is never moved.
create function atum_private.company_work_personal_cutoff(p_device uuid) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum_private.work_routes(device_service_id, enrollment_epoch)
    select device_service_id, enrollment_epoch from atum_private.device_services where device_service_id = p_device
    on conflict (device_service_id) do nothing;
  perform atum_private.work_route_cutoff(p_device);
  update atum_private.work_routes
    set grant_accepted_ms = null, grant_epoch = null,
        personal_floor_epoch = greatest(coalesce(personal_floor_epoch, 0), route_epoch + 1),
        personal_floor_at = clock_timestamp(), updated_at = clock_timestamp()
    where device_service_id = p_device;
  delete from atum_private.device_service_work_t3_mcp where device_service_id = p_device;
end $$;

-- Step 3 of the lock order: device rows by ID, then phone rows by ID, shared.
create function atum_private.company_work_lock_clients(variadic p_ids uuid[]) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform 1 from atum_private.device_services
    where device_service_id = any(p_ids) order by device_service_id for share;
  perform 1 from atum_private.work_phones where phone_id = any(p_ids) order by phone_id for share;
end $$;

-- The client's registry kind when its registered identity key and epoch are current, else null. The kind comes
-- from which registry holds the row, never from the request.
create function atum_private.company_work_client(p_actor uuid, p_client uuid, p_epoch integer, p_key_id text)
returns text
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_actor is null or p_client is null or p_epoch is null or p_key_id is null then return null; end if;
  if exists (select 1 from atum_private.device_services where device_service_id = p_client
      and owner_principal = p_actor and state = 'active' and enrollment_epoch = p_epoch
      and identity_key_id = p_key_id) then
    return 'desktop';
  end if;
  if exists (select 1 from atum_private.work_phones where phone_id = p_client
      and owner_principal = p_actor and state = 'active' and epoch = p_epoch and identity_key_id = p_key_id) then
    return 'ios';
  end if;
  return null;
end $$;

-- Record a nonce once per signing device inside the 10-minute window. False on a replay.
create function atum_private.company_work_nonce(p_device uuid, p_nonce text) returns boolean
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_rows integer;
begin
  delete from atum_private.company_work_host_nonces
    where device_service_id = p_device and seen_at < clock_timestamp() - interval '10 minutes';
  insert into atum_private.company_work_host_nonces(device_service_id, nonce) values (p_device, p_nonce)
    on conflict (device_service_id, nonce) do nothing;
  get diagnostics v_rows = row_count;
  return v_rows = 1;
end $$;

create function atum_private.company_work_event(p_designation uuid, p_event text, p_epoch bigint, p_role text)
returns void
language sql security definer set search_path = pg_catalog, pg_temp as $$
  insert into atum_private.company_work_designation_events(designation, event, designation_epoch, actor_role)
    values (p_designation, p_event, p_epoch, p_role)
$$;

-- Raise `agen` and tell the host once. Only the newest `authority_changed` row is kept: the host re-reads the
-- current values on every sync, so older notices carry nothing.
create function atum_private.company_work_change(p_designation uuid) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_seq bigint;
begin
  update atum_private.company_work_designations
    set agen = agen + 1, head_seq = head_seq + 1, updated_at = clock_timestamp()
    where id = p_designation returning head_seq into v_seq;
  if not found then return; end if;
  delete from atum_private.company_work_sync_changes where designation = p_designation and kind = 'authority_changed';
  insert into atum_private.company_work_sync_changes(designation, seq, kind) values (p_designation, v_seq, 'authority_changed');
end $$;

-- Daily Work pool (§7.3): this company's Work runs opened since the database current_date. Independent of the
-- chat and Board meter.
create function atum_private.company_work_daily_used(p_company uuid) returns bigint
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(sum(coalesce(r.charged, r.ceiling)), 0)::bigint
  from atum_private.company_work_runs r where r.company = p_company and r.opened_at >= current_date
$$;

-- The funding gate for a new run (§7.4): null when a run of `p_ceiling` (default: the task limit) may open.
create function atum_private.company_work_funding_gate(p_company uuid, p_ceiling bigint) returns text
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  pol atum_private.company_funding_policy;
  v_need bigint;
begin
  select * into pol from atum_private.company_funding_policy where company = p_company;
  if not found or not pol.enabled then return 'funding_unavailable'; end if;
  if exists (select 1 from atum_private.hermes_payer_stops where payer = p_company) then return 'payer_stopped'; end if;
  v_need := coalesce(p_ceiling, pol.task_limit);
  if v_need > pol.task_limit then return 'funding_unavailable'; end if;
  if pol.company_daily_limit_micro_protons is not null
    and atum_private.company_work_daily_used(p_company)::numeric + v_need > pol.company_daily_limit_micro_protons then
    return 'daily_limit';
  end if;
  if (ledger._balances(p_company)->>'available')::bigint < v_need then return 'funding_unavailable'; end if;
  return null;
end $$;

-- Close, step 1 (§7.3): no further call is admitted and late usage has 10 minutes. Never touches the ledger.
create function atum_private.company_work_run_begin_close(p_run uuid, p_reason text) returns void
language sql security definer set search_path = pg_catalog, pg_temp as $$
  update atum_private.company_work_runs
    set state = 'closing', close_reason = p_reason, call_deadline = clock_timestamp() + interval '10 minutes'
    where id = p_run and state = 'open'
$$;

-- Close, steps 2 and 3, under the run row lock: once every allocated call has a charge, or at the deadline, each
-- call still without one costs its ceiling; then the hold is settled once and the result is stored.
create function atum_private.company_work_run_finish(p_run uuid) returns atum_private.company_work_runs
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.company_work_runs;
  v_total bigint;
  v_key text;
  v_result jsonb;
begin
  select * into r from atum_private.company_work_runs where id = p_run for update;
  if not found or r.state <> 'closing' then return r; end if;
  if clock_timestamp() < r.call_deadline and exists (select 1 from atum_private.company_work_model_calls c
      where c.reservation = r.id and c.charged is null) then
    return r;
  end if;
  update atum_private.company_work_model_calls
    set charged = ceiling, uncertain = true, charged_at = clock_timestamp()
    where reservation = r.id and charged is null;
  select coalesce(sum(charged), 0)::bigint into v_total
    from atum_private.company_work_model_calls where reservation = r.id;
  v_key := 'company-work-settle:' || r.id::text;
  v_result := ledger.settle_usage(r.hold, v_total, v_key);
  update atum_private.company_work_runs
    set state = 'settled', charged = v_total, released = r.ceiling - v_total, settle_key = v_key,
        settle_fingerprint = ledger._fingerprint(jsonb_build_array('settle_usage', r.hold, v_total)),
        settle_result = v_result, settled_at = clock_timestamp()
    where id = r.id returning * into r;
  return r;
end $$;

-- A designation leaves `active` (§4.2, §6.5). In the fixed order of step 4: the state change, the seal obligation
-- for that transition, the statement delete; then step 6: unredeemed tickets voided, open runs moved to `closing`.
-- Idempotent: a repeated revoke or retirement changes nothing further.
create function atum_private.company_work_leave_active(p_designation uuid, p_state text, p_reason text, p_role text)
returns boolean
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.company_work_designations;
  r record;
begin
  select * into d from atum_private.company_work_designations where id = p_designation for update;
  if not found or d.state <> 'active' then return false; end if;
  update atum_private.company_work_designations
    set state = p_state, suspend_reason = p_reason, transition = d.designation_epoch,
        released_at = case when p_state = 'released' then clock_timestamp() else released_at end,
        abandoned_at = case when p_state = 'abandoned' then clock_timestamp() else abandoned_at end,
        updated_at = clock_timestamp()
    where id = d.id;
  insert into atum_private.company_work_cleanup_obligations(home_id, transition, kind, designation, company, device_service_id)
    values (d.home_id, d.designation_epoch, 'seal', d.id, d.company, d.device_service_id)
    on conflict (home_id, transition, kind) do nothing;
  delete from atum_private.company_work_statements where designation = d.id;
  update atum_private.company_work_actions set state = 'void', state_reason = 'designation_' || p_state
    where designation = d.id and state = 'issued';
  for r in select id from atum_private.company_work_runs where designation = d.id and state = 'open' order by id for update loop
    perform atum_private.company_work_run_begin_close(r.id, 'designation_' || p_state);
  end loop;
  perform atum_private.company_work_change(d.id);
  perform atum_private.company_work_event(d.id,
    case when p_state = 'suspended' then 'suspended_' || p_reason else p_state end, d.designation_epoch, p_role);
  return true;
end $$;

-- The one-way erase mark (§4.2, §9.5). The caller holds the designation row and the home is not `active`. Pending
-- and claimed seal obligations of the home are superseded and one erase obligation is left for the transition.
create function atum_private.company_work_mark_erase(p_designation uuid, p_actor uuid, p_role text) returns bigint
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.company_work_designations;
  v_transition bigint;
begin
  select * into d from atum_private.company_work_designations where id = p_designation for update;
  v_transition := coalesce(d.transition, d.designation_epoch);
  if d.erase_authorized_at is null then
    update atum_private.company_work_designations
      set erase_authorized_at = clock_timestamp(), erase_requested_by = p_actor, updated_at = clock_timestamp()
      where id = d.id;
    perform atum_private.company_work_event(d.id, 'erase_authorized', d.designation_epoch, p_role);
  end if;
  update atum_private.company_work_cleanup_obligations
    set state = 'superseded', claim_id = null, claimant = null, claimant_device = null, claimant_epoch = null, claimed_at = null
    where home_id = d.home_id and kind = 'seal' and state in ('pending', 'claimed');
  insert into atum_private.company_work_cleanup_obligations(home_id, transition, kind, designation, company, device_service_id)
    values (d.home_id, v_transition, 'erase', d.id, d.company, d.device_service_id)
    on conflict (home_id, transition, kind) do nothing;
  return v_transition;
end $$;

-- Host proof admission (§6.4). The Shell verified the proof signature under the registered identity key
-- `p_verified_key_id`; here the proof decides which device is acting. Locks, in order: the workspace row (shared),
-- the host device and an optional client (shared), then the designation row. `sync` alone may present the host's
-- last known designation epoch, in a state that is not final.
create function atum_private.company_work_host_gate(
  p_owner uuid, p_proof jsonb, p_op text, p_verified_key_id text,
  p_stale_ok boolean, p_for_update boolean, p_client uuid default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.company_work_designations;
  v_device uuid;
  v_designation uuid;
  v_epoch bigint;
begin
  if p_owner is null or p_proof is null or jsonb_typeof(p_proof) is distinct from 'object'
    or exists (select 1 from jsonb_object_keys(p_proof) k
      where k not in ('op', 'deviceServiceId', 'enrollmentEpoch', 'designation', 'linkEpoch', 'bodySha256', 'nonce', 'iat'))
    or coalesce(p_proof->>'deviceServiceId', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or coalesce(p_proof->>'enrollmentEpoch', '') !~ '^[1-9][0-9]{0,8}$'
    or jsonb_typeof(p_proof->'designation') is distinct from 'object'
    or coalesce(p_proof#>>'{designation,id}', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or coalesce(p_proof#>>'{designation,epoch}', '') !~ '^[1-9][0-9]{0,15}$'
    or coalesce(p_proof->>'linkEpoch', '') !~ '^[1-9][0-9]{0,15}$'
    or coalesce(p_proof->>'bodySha256', '') !~ '^[0-9a-f]{64}$'
    or coalesce(p_proof->>'nonce', '') !~ '^[A-Za-z0-9_-]{16,128}$'
    or coalesce(p_proof->>'iat', '') !~ '^[0-9]{1,12}$'
    or p_verified_key_id is null
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  if p_proof->>'op' is distinct from p_op
    or abs((p_proof->>'iat')::bigint - floor(extract(epoch from clock_timestamp()))::bigint) > 60 then
    return atum_private.company_work_refuse('bad_host_proof');
  end if;
  v_device := (p_proof->>'deviceServiceId')::uuid;
  v_designation := (p_proof#>>'{designation,id}')::uuid;
  v_epoch := (p_proof#>>'{designation,epoch}')::bigint;
  select * into d from atum_private.company_work_designations where id = v_designation;
  if not found then return atum_private.company_work_refuse('host_unknown'); end if;
  perform 1 from atum_private.company_workspaces where principal = d.company for share;
  perform atum_private.company_work_lock_clients(v_device, p_client);
  if not exists (select 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active')
    or not exists (select 1 from atum_private.device_services where device_service_id = v_device
      and owner_principal = p_owner and state = 'active'
      and enrollment_epoch = (p_proof->>'enrollmentEpoch')::integer and identity_key_id = p_verified_key_id) then
    return atum_private.company_work_refuse('bad_host_proof');
  end if;
  if p_for_update then
    select * into d from atum_private.company_work_designations where id = v_designation for update;
  else
    select * into d from atum_private.company_work_designations where id = v_designation for share;
  end if;
  if not found then return atum_private.company_work_refuse('host_unknown'); end if;
  if d.device_service_id is distinct from v_device
    or d.enrollment_epoch is distinct from (p_proof->>'enrollmentEpoch')::integer then
    return atum_private.company_work_refuse('bad_host_proof');
  end if;
  if v_epoch <> d.designation_epoch
    and not (p_stale_ok and v_epoch < d.designation_epoch and d.state not in ('abandoned', 'erased')) then
    return atum_private.company_work_refuse('stale_binding');
  end if;
  if not atum_private.company_work_nonce(v_device, p_proof->>'nonce') then
    return atum_private.company_work_refuse('bad_host_proof');
  end if;
  return jsonb_build_object('ok', true, 'designation', d.id);
end $$;

create function atum_private.company_work_state_refusal(p_state text) returns jsonb
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select atum_private.company_work_refuse(case p_state
    when 'suspended' then 'host_suspended' when 'released' then 'host_released' else 'host_unknown' end)
$$;

-- A resume supersedes every seal obligation of an earlier transition, and any claim on it (§4.2).
create function atum_private.company_work_supersede_seals(p_home uuid) returns void
language sql security definer set search_path = pg_catalog, pg_temp as $$
  update atum_private.company_work_cleanup_obligations
    set state = 'superseded', claim_id = null, claimant = null, claimant_device = null, claimant_epoch = null, claimed_at = null
    where home_id = p_home and kind = 'seal' and state in ('pending', 'claimed')
$$;

-- ── 3. Settings, summary and host management (§5.3, §10.2) ───────────────────────────────────────────────────────

-- The Work switch. Off suspends the host (`work_off`). On resumes the same home in place with a fresh authority
-- epoch when no erase is authorised, the custodian is still an owner or admin on the project and the device is
-- active at the same enrolment epoch; otherwise the home becomes `custodian_lost`, or stays suspended when an erase
-- is authorised. No cleanup claim is involved.
create function atum.company_work_configure(p_actor uuid, p_company uuid, p_enabled boolean) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  s atum_private.company_work_settings;
  d atum_private.company_work_designations;
  v_role text;
  v_device uuid;
  v_epoch bigint;
begin
  if p_actor is null or p_company is null or p_enabled is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for update;
  if not found then return atum_private.company_work_refuse('not_member'); end if;
  v_role := atum_private.company_work_role(p_actor, p_company);
  if v_role is null then return atum_private.company_work_refuse('not_member'); end if;
  if v_role not in ('owner', 'admin') then return atum_private.company_work_refuse('authority_denied'); end if;
  select device_service_id into v_device from atum_private.company_work_designations
    where company = p_company and state in ('active', 'suspended', 'released');
  perform atum_private.company_work_lock_clients(v_device);
  select * into d from atum_private.company_work_designations
    where company = p_company and state in ('active', 'suspended', 'released') for update;
  select * into s from atum_private.company_work_settings where company = p_company for update;
  if not found then
    insert into atum_private.company_work_settings(company, enabled, set_by)
      values (p_company, p_enabled, p_actor) returning * into s;
  elsif s.enabled is distinct from p_enabled then
    update atum_private.company_work_settings
      set enabled = p_enabled, revision = revision + 1, set_by = p_actor, set_at = clock_timestamp()
      where company = p_company returning * into s;
  else
    return jsonb_build_object('ok', true, 'companyId', p_company, 'enabled', s.enabled, 'revision', s.revision,
      'setAt', atum_private.company_work_ts(s.set_at));
  end if;
  if d.id is not null and not p_enabled then
    perform atum_private.company_work_leave_active(d.id, 'suspended', 'work_off', v_role);
  elsif d.id is not null and d.state = 'suspended' and d.suspend_reason = 'work_off' and d.erase_authorized_at is null then
    if d.custodian is not null
      and atum_private.company_work_role(d.custodian, p_company) in ('owner', 'admin')
      and exists (select 1 from atum_private.company_project_members pm
        where pm.company = d.company and pm.project = d.company_project and pm.member = d.custodian)
      and exists (select 1 from atum_private.device_services v where v.device_service_id = d.device_service_id
        and v.owner_principal = d.custodian and v.state = 'active' and v.enrollment_epoch = d.enrollment_epoch) then
      update atum_private.company_work_settings set designation_epoch_seq = designation_epoch_seq + 1
        where company = p_company returning designation_epoch_seq into v_epoch;
      update atum_private.company_work_designations
        set state = 'active', suspend_reason = null, designation_epoch = v_epoch, updated_at = clock_timestamp()
        where id = d.id;
      perform atum_private.company_work_supersede_seals(d.home_id);
      perform atum_private.company_work_change(d.id);
      perform atum_private.company_work_event(d.id, 'resumed', v_epoch, v_role);
    else
      update atum_private.company_work_designations
        set suspend_reason = 'custodian_lost', updated_at = clock_timestamp() where id = d.id;
      perform atum_private.company_work_change(d.id);
      perform atum_private.company_work_event(d.id, 'suspended_custodian_lost', d.designation_epoch, 'system');
    end if;
  end if;
  return jsonb_build_object('ok', true, 'companyId', p_company, 'enabled', s.enabled, 'revision', s.revision,
    'setAt', atum_private.company_work_ts(s.set_at));
end $$;

-- Host card, project access, the caller's authority, and spend state for owner and admin.
create function atum.company_work_read(p_actor uuid, p_company uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  s atum_private.company_work_settings;
  d atum_private.company_work_designations;
  st atum_private.company_work_statements;
  v_role text;
  v_enabled boolean;
  v_on_project boolean := false;
  v_authority text;
  v_gate text;
  v_funding boolean;
  v_host jsonb;
  v_spend jsonb;
begin
  if p_actor is null or p_company is null then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  v_role := atum_private.company_work_role(p_actor, p_company);
  if v_role is null then return atum_private.company_work_refuse('not_member'); end if;
  select * into s from atum_private.company_work_settings where company = p_company;
  v_enabled := coalesce(s.enabled, false);
  -- The live host, else the most recent lost one (shown as lost until its erase is confirmed).
  select * into d from atum_private.company_work_designations
    where company = p_company and state <> 'erased'
    order by (state in ('active', 'suspended', 'released')) desc, designated_at desc limit 1;
  if found then
    v_on_project := exists (select 1 from atum_private.company_project_members pm
      where pm.company = d.company and pm.project = d.company_project and pm.member = p_actor);
  end if;
  if v_on_project then
    v_authority := atum_private.company_work_authority(p_actor, d.id);
    select * into st from atum_private.company_work_statements
      where designation = d.id and designation_epoch = d.designation_epoch
        and expires_at_ms > floor(extract(epoch from clock_timestamp()) * 1000);
    v_host := jsonb_build_object(
      'designationId', d.id, 'designationEpoch', d.designation_epoch, 'agen', d.agen, 'homeId', d.home_id,
      'companyProjectId', d.company_project,
      'projectName', (select p.display_name from atum_private.company_projects p where p.id = d.company_project),
      'state', d.state, 'suspendReason', d.suspend_reason, 'eraseAuthorized', d.erase_authorized_at is not null,
      'memberAuthority', d.member_authority, 'lastSyncAt', atum_private.company_work_ts(d.last_sync_at),
      'online', d.state = 'active' and d.last_sync_at is not null
        and d.last_sync_at >= clock_timestamp() - interval '90 seconds',
      'endpoint', case when d.state = 'active' then st.endpoint end);
  end if;
  if v_role in ('owner', 'admin') then
    v_gate := atum_private.company_work_funding_gate(p_company, null);
    v_funding := exists (select 1 from atum_private.company_funding_policy f where f.company = p_company and f.enabled);
    v_spend := jsonb_build_object(
      'state', case when not v_enabled or not v_funding then 'off'
        when v_gate = 'payer_stopped' then 'payer_stopped'
        when v_gate = 'daily_limit' then 'daily_limit_reached'
        when v_gate = 'funding_unavailable' then 'low_balance' else 'on' end,
      'fundingEnabled', v_funding,
      'payerStopped', exists (select 1 from atum_private.hermes_payer_stops ps where ps.payer = p_company));
  end if;
  return jsonb_build_object('ok', true, 'companyId', p_company, 'contract', 'atum.company-work/1',
    'workEnabled', v_enabled, 'allowOnce', false, 'callerRole', v_role, 'callerAuthority', v_authority,
    'projectAccess', case when v_on_project then 'on_project' else 'none_for_you' end,
    'spend', v_spend, 'host', v_host);
end $$;

-- First designation and in-place resume (§4.2). `p_request` is the DesignateRequest the Shell verified under the
-- caller's own device identity key `p_verified_key_id`. Lock order: workspace, owner advisory lock, device row,
-- designation row, settings.
create function atum.company_work_host_designate(p_owner uuid, p_request jsonb, p_verified_key_id text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  c_uuid constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  c_hex constant text := '^[0-9a-f]{64}$';
  q atum_private.company_work_requests;
  dev atum_private.device_services;
  d atum_private.company_work_designations;
  s atum_private.company_work_settings;
  v_request uuid; v_company uuid; v_project uuid; v_device uuid; v_home uuid; v_resume uuid; v_env uuid;
  v_enrollment integer;
  v_digest text;
  v_role text;
  v_epoch bigint;
  v_old_device uuid;
  v_result jsonb;
begin
  if p_owner is null or p_verified_key_id is null or p_request is null or jsonb_typeof(p_request) is distinct from 'object'
    or exists (select 1 from jsonb_object_keys(p_request) k where k not in ('requestId', 'company', 'companyProject',
      'deviceServiceId', 'enrollmentEpoch', 'environmentId', 'environmentKeySha256', 'workProjectId', 'workspaceDigest',
      'rootDigest', 'homeId', 'resume', 'custodyAttestation', 'nonce', 'iat'))
    or coalesce(p_request->>'requestId', '') !~ c_uuid or coalesce(p_request->>'company', '') !~ c_uuid
    or coalesce(p_request->>'companyProject', '') !~ c_uuid or coalesce(p_request->>'deviceServiceId', '') !~ c_uuid
    or coalesce(p_request->>'environmentId', '') !~ c_uuid or coalesce(p_request->>'homeId', '') !~ c_uuid
    or coalesce(p_request->>'enrollmentEpoch', '') !~ '^[1-9][0-9]{0,8}$'
    or coalesce(p_request->>'environmentKeySha256', '') !~ c_hex or coalesce(p_request->>'workspaceDigest', '') !~ c_hex
    or coalesce(p_request->>'rootDigest', '') !~ c_hex
    or not atum_private.company_work_opaque_ok(p_request->>'workProjectId')
    or p_request->>'custodyAttestation' is distinct from 'dedicated_account_single_project'
    or coalesce(p_request->>'nonce', '') !~ '^[A-Za-z0-9_-]{16,128}$'
    or coalesce(p_request->>'iat', '') !~ '^[0-9]{1,12}$'
    or not (p_request ? 'resume')
    or (jsonb_typeof(p_request->'resume') <> 'null' and (jsonb_typeof(p_request->'resume') <> 'object'
      or coalesce(p_request#>>'{resume,designation}', '') !~ c_uuid
      or exists (select 1 from jsonb_object_keys(p_request->'resume') k where k <> 'designation')))
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  v_request := (p_request->>'requestId')::uuid; v_company := (p_request->>'company')::uuid;
  v_project := (p_request->>'companyProject')::uuid; v_device := (p_request->>'deviceServiceId')::uuid;
  v_home := (p_request->>'homeId')::uuid; v_env := (p_request->>'environmentId')::uuid;
  v_enrollment := (p_request->>'enrollmentEpoch')::integer;
  v_resume := (p_request#>>'{resume,designation}')::uuid;
  v_digest := encode(extensions.digest(convert_to(p_request::text, 'UTF8'), 'sha256'), 'hex');

  perform 1 from atum_private.company_workspaces where principal = v_company and retired_at is null for update;
  if not found then return atum_private.company_work_refuse('not_member'); end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then return atum_private.company_work_refuse('device_not_registered'); end if;
  select * into dev from atum_private.device_services
    where device_service_id = v_device and owner_principal = p_owner for update;
  if not found or dev.state <> 'active' or dev.enrollment_epoch <> v_enrollment then
    return atum_private.company_work_refuse('device_not_registered');
  end if;
  if dev.identity_key_id <> p_verified_key_id then return atum_private.company_work_refuse('bad_signature'); end if;

  -- The same requestId with the same bytes returns the same result; different bytes conflict.
  select * into q from atum_private.company_work_requests where request_id = v_request;
  if found then
    if q.digest = v_digest and q.device_service_id = v_device then return q.result; end if;
    return atum_private.company_work_refuse('idempotency_conflict');
  end if;
  if abs((p_request->>'iat')::bigint - floor(extract(epoch from clock_timestamp()))::bigint) > 60
    or not atum_private.company_work_nonce(v_device, p_request->>'nonce') then
    return atum_private.company_work_refuse('bad_signature');
  end if;

  v_role := atum_private.company_work_role(p_owner, v_company);
  if v_role is null then return atum_private.company_work_refuse('not_member'); end if;
  if v_role not in ('owner', 'admin') then return atum_private.company_work_refuse('authority_denied'); end if;
  if not exists (select 1 from atum_private.company_project_members pm
      where pm.company = v_company and pm.project = v_project and pm.member = p_owner) then
    return atum_private.company_work_refuse('no_project');
  end if;

  if v_resume is null then
    perform 1 from atum_private.company_work_designations
      where company = v_company and state in ('active', 'suspended', 'released') for update;
    -- Final company erasure removes the designation, but the home's transition and receipt keys live on.
    if found or exists (select 1 from atum_private.company_work_designations where home_id = v_home)
      or exists (select 1 from atum_private.company_work_cleanup_obligations where home_id = v_home) then
      return atum_private.company_work_refuse('resume_conflict');
    end if;
    -- A different project or company needs a confirmed erase for this device and a new home.
    if atum_private.work_device_company_host(v_device) then
      return atum_private.company_work_refuse('cleanup_required');
    end if;
  else
    select * into d from atum_private.company_work_designations where id = v_resume for update;
    if not found or d.company <> v_company or d.company_project <> v_project or d.home_id <> v_home then
      return atum_private.company_work_refuse('resume_conflict');
    end if;
    if d.erase_authorized_at is not null then return atum_private.company_work_refuse('erase_authorized'); end if;
    if d.state not in ('suspended', 'released') then return atum_private.company_work_refuse('resume_conflict'); end if;
    if d.environment_id <> v_env or d.work_project_id <> p_request->>'workProjectId'
      or d.workspace_digest <> p_request->>'workspaceDigest' then
      return atum_private.company_work_refuse('stale_binding');
    end if;
    -- The resuming device must not be held by another home.
    if exists (select 1 from atum_private.company_work_designations x
        where x.device_service_id = v_device and x.id <> d.id and x.state <> 'erased')
      or exists (select 1 from atum_private.company_work_cleanup_obligations o
        where o.device_service_id = v_device and o.home_id <> d.home_id
          and not exists (select 1 from atum_private.company_work_cleanup_obligations e
            where e.home_id = o.home_id and e.kind = 'erase' and e.state = 'confirmed')) then
      return atum_private.company_work_refuse('cleanup_required');
    end if;
  end if;

  select * into s from atum_private.company_work_settings where company = v_company for update;
  if not found or not s.enabled then return atum_private.company_work_refuse('capability_off'); end if;

  -- §4.4: Personal authority on this device ends in the same transaction.
  perform atum_private.company_work_personal_cutoff(v_device);
  update atum_private.company_work_settings set designation_epoch_seq = designation_epoch_seq + 1
    where company = v_company returning designation_epoch_seq into v_epoch;
  if v_resume is null then
    insert into atum_private.company_work_designations(home_id, company, company_project, device_service_id,
        enrollment_epoch, custodian, designation_epoch, environment_id, environment_key_sha256, work_project_id,
        workspace_digest, root_digest, custody_attestation, state, designated_by)
      values (v_home, v_company, v_project, v_device, v_enrollment, p_owner, v_epoch, v_env,
        p_request->>'environmentKeySha256', p_request->>'workProjectId', p_request->>'workspaceDigest',
        p_request->>'rootDigest', p_request->>'custodyAttestation', 'active', p_owner)
      returning * into d;
    perform atum_private.company_work_event(d.id, 'designated', v_epoch, v_role);
  else
    v_old_device := d.device_service_id;
    update atum_private.company_work_designations
      set device_service_id = v_device, enrollment_epoch = v_enrollment, custodian = p_owner,
          designation_epoch = v_epoch, state = 'active', suspend_reason = null,
          environment_key_sha256 = p_request->>'environmentKeySha256', root_digest = p_request->>'rootDigest',
          link_epoch = 0, last_sync_at = null, released_by = null, released_at = null, updated_at = clock_timestamp()
      where id = d.id;
    perform atum_private.company_work_supersede_seals(d.home_id);
    perform atum_private.company_work_change(d.id);
    perform atum_private.company_work_event(d.id, 'resumed', v_epoch, v_role);
    select * into d from atum_private.company_work_designations where id = d.id;
  end if;
  -- B2: existing RD-7 records for the device are overridden, and the phone host statement is dropped.
  perform atum_private.company_work_rd7_sync(v_device);
  if v_old_device is distinct from v_device then perform atum_private.company_work_rd7_sync(v_old_device); end if;

  v_result := jsonb_build_object('ok', true,
    'designation', jsonb_build_object('id', d.id, 'epoch', d.designation_epoch, 'agen', d.agen, 'homeId', d.home_id,
      'company', d.company, 'companyProject', d.company_project, 'state', d.state, 'memberAuthority', d.member_authority),
    'resumed', v_resume is not null, 'recordedAt', atum_private.company_work_ts(clock_timestamp()));
  insert into atum_private.company_work_requests(request_id, device_service_id, digest, result)
    values (v_request, v_device, v_digest, v_result);
  return v_result;
end $$;

-- Host statement (§4.2). The Shell verified the Mac identity signature, the environment countersignature and the
-- host proof. Mint needs a statement for the current epoch.
create function atum.company_work_statement_set(
  p_owner uuid, p_statement jsonb, p_signature text, p_environment_signature text, p_proof jsonb, p_verified_key_id text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.company_work_designations;
  g jsonb;
  v_now_ms bigint := floor(extract(epoch from clock_timestamp()) * 1000);
  v_issued bigint; v_expires bigint; v_link bigint;
begin
  if p_statement is null or jsonb_typeof(p_statement) is distinct from 'object'
    or coalesce(p_signature, '') !~ '^[A-Za-z0-9_-]{86}$' or coalesce(p_environment_signature, '') !~ '^[A-Za-z0-9_-]{86}$'
    or exists (select 1 from jsonb_object_keys(p_statement) k where k not in ('deviceServiceId', 'enrollmentEpoch',
      'company', 'designation', 'linkEpoch', 'environmentId', 'environmentKeyPem', 'endpoint', 'doorContract', 'homeId',
      'rootDigest', 'profileDigest', 'custodyAttestation', 'issuedAt', 'expiresAt'))
    or coalesce(p_statement->>'issuedAt', '') !~ '^[0-9]{1,16}$' or coalesce(p_statement->>'expiresAt', '') !~ '^[0-9]{1,16}$'
    or coalesce(p_statement->>'linkEpoch', '') !~ '^[1-9][0-9]{0,15}$'
    or coalesce(p_statement->>'profileDigest', '') !~ '^[0-9a-f]{64}$'
    or coalesce(p_statement->>'environmentKeyPem', '') !~ E'^-----BEGIN PUBLIC KEY-----\n[A-Za-z0-9+/=\n]+\n-----END PUBLIC KEY-----$'
    or length(p_statement->>'environmentKeyPem') not between 64 and 4096
    or coalesce(p_statement->>'endpoint', '') !~ '^https://[a-z0-9][a-z0-9.-]{0,251}[a-z0-9](:[0-9]{1,5})?$'
    or length(p_statement->>'endpoint') > 270
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  v_issued := (p_statement->>'issuedAt')::bigint; v_expires := (p_statement->>'expiresAt')::bigint;
  v_link := (p_statement->>'linkEpoch')::bigint;
  if v_expires <= v_issued or v_expires - v_issued > 900000 then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  g := atum_private.company_work_host_gate(p_owner, p_proof, 'company_work_host_statement_set', p_verified_key_id, false, true);
  if not (g->>'ok')::boolean then return g; end if;
  select * into d from atum_private.company_work_designations where id = (g->>'designation')::uuid;
  if d.state <> 'active' then return atum_private.company_work_state_refusal(d.state); end if;
  if p_statement->>'deviceServiceId' is distinct from d.device_service_id::text
    or p_statement->>'enrollmentEpoch' is distinct from d.enrollment_epoch::text
    or p_statement->>'company' is distinct from d.company::text
    or p_statement#>>'{designation,id}' is distinct from d.id::text
    or p_statement#>>'{designation,epoch}' is distinct from d.designation_epoch::text
    or p_statement->>'linkEpoch' is distinct from p_proof->>'linkEpoch'
    or p_statement->>'environmentId' is distinct from d.environment_id::text
    or encode(extensions.digest(convert_to(p_statement->>'environmentKeyPem', 'UTF8'), 'sha256'), 'hex') <> d.environment_key_sha256
    or p_statement->>'homeId' is distinct from d.home_id::text
    or p_statement->>'rootDigest' is distinct from d.root_digest
    or p_statement->>'doorContract' is distinct from 'atum.company-work/1'
    or p_statement->>'custodyAttestation' is distinct from d.custody_attestation
    or v_link < d.link_epoch or v_expires <= v_now_ms or v_issued > v_now_ms + 60000 then
    return atum_private.company_work_refuse('stale_binding');
  end if;
  insert into atum_private.company_work_statements(designation, designation_epoch, device_service_id, enrollment_epoch,
      link_epoch, environment_id, environment_key_pem, endpoint, statement, signature, environment_signature,
      issued_at_ms, expires_at_ms, recorded_at)
    values (d.id, d.designation_epoch, d.device_service_id, d.enrollment_epoch, v_link, d.environment_id,
      p_statement->>'environmentKeyPem', p_statement->>'endpoint', p_statement, p_signature, p_environment_signature,
      v_issued, v_expires, clock_timestamp())
    on conflict (designation) do update set designation_epoch = excluded.designation_epoch,
      device_service_id = excluded.device_service_id, enrollment_epoch = excluded.enrollment_epoch,
      link_epoch = excluded.link_epoch, environment_id = excluded.environment_id,
      environment_key_pem = excluded.environment_key_pem, endpoint = excluded.endpoint, statement = excluded.statement,
      signature = excluded.signature, environment_signature = excluded.environment_signature,
      issued_at_ms = excluded.issued_at_ms, expires_at_ms = excluded.expires_at_ms, recorded_at = excluded.recorded_at;
  update atum_private.company_work_designations set link_epoch = v_link, updated_at = clock_timestamp() where id = d.id;
  return jsonb_build_object('ok', true, 'designationId', d.id, 'designationEpoch', d.designation_epoch,
    'deviceServiceId', d.device_service_id, 'enrollmentEpoch', d.enrollment_epoch, 'environmentId', d.environment_id,
    'expiresAt', v_expires, 'recordedAt', v_now_ms);
end $$;

-- The host's own channel (§4.5): how the host learns the current epoch, state and fence generation. Changes the
-- host has applied are deleted; a `member_erased` notice is deleted on acknowledgement.
create function atum.company_work_host_sync(
  p_owner uuid, p_link_epoch bigint, p_last_applied_seq bigint, p_proof jsonb, p_verified_key_id text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.company_work_designations;
  s atum_private.company_work_settings;
  g jsonb;
  v_gate text;
  v_changes jsonb;
begin
  if p_link_epoch is null or p_link_epoch < 1 or p_last_applied_seq is null or p_last_applied_seq < 0 then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  g := atum_private.company_work_host_gate(p_owner, p_proof, 'company_work_host_sync', p_verified_key_id, true, true);
  if not (g->>'ok')::boolean then return g; end if;
  select * into d from atum_private.company_work_designations where id = (g->>'designation')::uuid;
  if p_link_epoch::text is distinct from p_proof->>'linkEpoch' or p_link_epoch < d.link_epoch then
    return atum_private.company_work_refuse('stale_binding');
  end if;
  update atum_private.company_work_designations
    set last_sync_at = clock_timestamp(), link_epoch = p_link_epoch,
        applied_seq = greatest(applied_seq, least(p_last_applied_seq, head_seq)), updated_at = clock_timestamp()
    where id = d.id returning * into d;
  delete from atum_private.company_work_sync_changes where designation = d.id and seq <= d.applied_seq;
  select coalesce(jsonb_agg(jsonb_build_object('seq', c.seq, 'kind', c.kind, 'memberRef', c.member_ref,
      'at', atum_private.company_work_ts(c.at)) order by c.seq), '[]'::jsonb) into v_changes
    from (select * from atum_private.company_work_sync_changes where designation = d.id order by seq limit 128) c;
  select * into s from atum_private.company_work_settings where company = d.company;
  v_gate := atum_private.company_work_funding_gate(d.company, null);
  return jsonb_build_object('ok', true,
    'designation', jsonb_build_object('id', d.id, 'epoch', d.designation_epoch, 'state', d.state, 'suspendReason', d.suspend_reason),
    'agen', d.agen, 'switchRevision', coalesce(s.revision, 0),
    'fundingState', case when v_gate is null then 'available' when v_gate = 'daily_limit' then 'at_limit'
      when v_gate = 'funding_unavailable' and exists (select 1 from atum_private.company_funding_policy f
        where f.company = d.company and f.enabled) then 'at_limit' else 'unavailable' end,
    'changes', v_changes, 'serverTime', floor(extract(epoch from clock_timestamp()))::bigint);
end $$;

-- `member_authority` for members on the project (§5.1). Raises `agen`.
create function atum.company_work_set_authority(p_actor uuid, p_company uuid, p_member_authority text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.company_work_designations;
  v_role text;
begin
  if p_actor is null or p_company is null or p_member_authority is null
    or p_member_authority not in ('read', 'reply', 'approve') then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for share;
  if not found then return atum_private.company_work_refuse('not_member'); end if;
  v_role := atum_private.company_work_role(p_actor, p_company);
  if v_role is null then return atum_private.company_work_refuse('not_member'); end if;
  if v_role not in ('owner', 'admin') then return atum_private.company_work_refuse('authority_denied'); end if;
  select * into d from atum_private.company_work_designations
    where company = p_company and state in ('active', 'suspended', 'released') for update;
  if not found then return atum_private.company_work_refuse('host_unknown'); end if;
  if d.member_authority is distinct from p_member_authority then
    update atum_private.company_work_designations
      set member_authority = p_member_authority, member_authority_set_by = p_actor,
          member_authority_set_at = clock_timestamp()
      where id = d.id;
    perform atum_private.company_work_change(d.id);
    perform atum_private.company_work_event(d.id, 'authority_set', d.designation_epoch, v_role);
  end if;
  select * into d from atum_private.company_work_designations where id = d.id;
  return jsonb_build_object('ok', true, 'designationId', d.id, 'designationEpoch', d.designation_epoch, 'agen', d.agen,
    'memberAuthority', d.member_authority, 'updatedAt', atum_private.company_work_ts(d.updated_at));
end $$;

-- An owner or admin ends the designation: the home is sealed and may be resumed by the same company and project.
create function atum.company_work_host_release(p_actor uuid, p_company uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.company_work_designations;
  v_role text;
begin
  if p_actor is null or p_company is null then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  perform 1 from atum_private.company_workspaces where principal = p_company for update;
  if not found then return atum_private.company_work_refuse('not_member'); end if;
  v_role := atum_private.company_work_role(p_actor, p_company, true);
  if v_role is null then return atum_private.company_work_refuse('not_member'); end if;
  if v_role not in ('owner', 'admin') then return atum_private.company_work_refuse('authority_denied'); end if;
  select * into d from atum_private.company_work_designations
    where company = p_company and state in ('active', 'suspended', 'released') for update;
  if not found then return atum_private.company_work_refuse('host_unknown'); end if;
  if d.state = 'active' then
    perform atum_private.company_work_leave_active(d.id, 'released', null, v_role);
  elsif d.state = 'suspended' then
    update atum_private.company_work_designations
      set state = 'released', suspend_reason = null, released_at = clock_timestamp(), updated_at = clock_timestamp()
      where id = d.id;
    perform atum_private.company_work_change(d.id);
    perform atum_private.company_work_event(d.id, 'released', d.designation_epoch, v_role);
  end if;
  update atum_private.company_work_designations set released_by = p_actor where id = d.id and released_by is null;
  select * into d from atum_private.company_work_designations where id = d.id;
  return jsonb_build_object('ok', true, 'designationId', d.id, 'designationEpoch', d.designation_epoch,
    'state', d.state, 'transition', d.transition,
    'cleanupKind', case when d.erase_authorized_at is null then 'seal' else 'erase' end,
    'releasedAt', atum_private.company_work_ts(d.released_at));
end $$;

-- Erase authorisation for a released or suspended home (§4.2): a one-way mark. Refused for an active home.
create function atum.company_work_host_erase_request(p_actor uuid, p_company uuid, p_designation uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.company_work_designations;
  v_role text;
  v_transition bigint;
begin
  if p_actor is null or p_company is null or p_designation is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform 1 from atum_private.company_workspaces where principal = p_company for update;
  if not found then return atum_private.company_work_refuse('not_member'); end if;
  v_role := atum_private.company_work_role(p_actor, p_company, true);
  if v_role is null then return atum_private.company_work_refuse('not_member'); end if;
  if v_role not in ('owner', 'admin') then return atum_private.company_work_refuse('authority_denied'); end if;
  select * into d from atum_private.company_work_designations where id = p_designation and company = p_company for update;
  if not found or d.state = 'erased' then return atum_private.company_work_refuse('host_unknown'); end if;
  if d.state = 'active' then return atum_private.company_work_refuse('stale_binding'); end if;
  if d.state = 'abandoned' then return atum_private.company_work_refuse('erase_authorized'); end if;
  v_transition := atum_private.company_work_mark_erase(d.id, p_actor, v_role);
  select * into d from atum_private.company_work_designations where id = d.id;
  return jsonb_build_object('ok', true, 'designationId', d.id, 'designationEpoch', d.designation_epoch, 'state', d.state,
    'eraseAuthorized', true, 'eraseAuthorizedAt', atum_private.company_work_ts(d.erase_authorized_at),
    'transition', v_transition, 'cleanupKind', 'erase');
end $$;

-- The owner declares the host lost (§4.2). Final: the row stops blocking the project and the company cap, the home
-- can never be resumed, and an erase obligation keeps the device excluded until an erase receipt arrives.
create function atum.company_work_host_abandon(p_actor uuid, p_company uuid, p_designation uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.company_work_designations;
  v_role text;
  v_transition bigint;
begin
  if p_actor is null or p_company is null or p_designation is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform 1 from atum_private.company_workspaces where principal = p_company for update;
  if not found then return atum_private.company_work_refuse('not_member'); end if;
  v_role := atum_private.company_work_role(p_actor, p_company, true);
  if v_role is null then return atum_private.company_work_refuse('not_member'); end if;
  if v_role <> 'owner' then return atum_private.company_work_refuse('authority_denied'); end if;
  select * into d from atum_private.company_work_designations where id = p_designation and company = p_company for update;
  if not found or d.state = 'erased' then return atum_private.company_work_refuse('host_unknown'); end if;
  if d.state = 'active' then
    perform atum_private.company_work_leave_active(d.id, 'abandoned', null, v_role);
  elsif d.state <> 'abandoned' then
    update atum_private.company_work_designations
      set state = 'abandoned', suspend_reason = null, abandoned_at = clock_timestamp(), updated_at = clock_timestamp()
      where id = d.id;
    perform atum_private.company_work_change(d.id);
    perform atum_private.company_work_event(d.id, 'abandoned', d.designation_epoch, v_role);
  end if;
  v_transition := atum_private.company_work_mark_erase(d.id, p_actor, v_role);
  delete from atum_private.company_work_host_refs where designation = d.id;
  delete from atum_private.company_work_sync_changes where designation = d.id and kind = 'member_erased';
  select * into d from atum_private.company_work_designations where id = d.id;
  return jsonb_build_object('ok', true, 'designationId', d.id, 'designationEpoch', d.designation_epoch,
    'state', d.state, 'eraseAuthorized', true, 'transition', v_transition, 'cleanupKind', 'erase',
    'abandonedAt', atum_private.company_work_ts(d.abandoned_at));
end $$;

-- Attribution for project members (§6.6): reference, role, kind and times. No text, command or path.
create function atum.company_work_directory(p_actor uuid, p_company uuid, p_thread text) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_actions jsonb;
begin
  if p_actor is null or p_company is null or not atum_private.company_work_opaque_ok(p_thread) then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  if atum_private.company_work_role(p_actor, p_company) is null then
    return atum_private.company_work_refuse('not_member');
  end if;
  if not exists (select 1 from atum_private.company_work_designations d
      join atum_private.company_project_members pm
        on pm.company = d.company and pm.project = d.company_project and pm.member = p_actor
      where d.company = p_company and d.state in ('active', 'suspended', 'released')) then
    return atum_private.company_work_refuse('no_project');
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('ticketId', a.ticket_id, 'actionId', a.action_id, 'kind', a.kind,
      'actorRef', a.actor_ref, 'actorErased', a.actor_erased, 'role', a.role, 'authority', a.authority,
      'clientKind', a.client_kind, 'state', a.state, 'issuedAt', atum_private.company_work_ts(a.issued_at),
      'redeemedAt', atum_private.company_work_ts(a.redeemed_at), 'settledAt', atum_private.company_work_ts(a.settled_at),
      'hostReportedOutcome', a.host_reported_outcome,
      'hostReportedAt', atum_private.company_work_ts(a.host_reported_at)) order by a.issued_at, a.ticket_id), '[]'::jsonb)
    into v_actions
  from (select x.* from atum_private.company_work_actions x
    join atum_private.company_work_designations d on d.id = x.designation and d.state in ('active', 'suspended', 'released')
    where x.company = p_company and x.thread = p_thread order by x.issued_at desc, x.ticket_id limit 200) a;
  return jsonb_build_object('ok', true, 'companyId', p_company, 'thread', p_thread, 'actions', v_actions);
end $$;

-- ── 4. Read assertion and tickets (§6) ───────────────────────────────────────────────────────────────────────────

-- Mint check for the 60-second read assertion (§6.1). The Shell verified the MintRequest signature under the
-- caller's registered identity key. Returns the claims the Shell signs; the principal is never among them.
create function atum.company_work_mint_check(
  p_actor uuid, p_company uuid, p_designation uuid, p_client uuid, p_client_epoch integer,
  p_iat bigint, p_nonce text, p_verified_key_id text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.company_work_designations;
  st atum_private.company_work_statements;
  w atum_private.company_workspaces;
  v_role text; v_kind text; v_authority text; v_inc bigint;
begin
  if p_actor is null or p_company is null or p_designation is null or p_client is null or p_client_epoch is null
    or p_client_epoch < 1 or p_iat is null or p_iat < 0 or coalesce(p_nonce, '') !~ '^[A-Za-z0-9_-]{16,128}$'
    or p_verified_key_id is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  select * into w from atum_private.company_workspaces where principal = p_company for share;
  v_role := atum_private.company_work_role(p_actor, p_company);
  if v_role is null then return atum_private.company_work_refuse('not_member'); end if;
  select * into d from atum_private.company_work_designations where id = p_designation and company = p_company;
  if not found then return atum_private.company_work_refuse('host_unknown'); end if;
  perform atum_private.company_work_lock_clients(p_client, d.device_service_id);
  select * into d from atum_private.company_work_designations where id = p_designation for share;
  v_kind := atum_private.company_work_client(p_actor, p_client, p_client_epoch, p_verified_key_id);
  if v_kind is null then return atum_private.company_work_refuse('device_not_registered'); end if;
  if abs(p_iat - floor(extract(epoch from clock_timestamp()))::bigint) > 60
    or not atum_private.company_work_nonce(p_client, p_nonce) then
    return atum_private.company_work_refuse('bad_signature');
  end if;
  if not exists (select 1 from atum_private.company_project_members pm
      where pm.company = d.company and pm.project = d.company_project and pm.member = p_actor) then
    return atum_private.company_work_refuse('no_project');
  end if;
  if d.state <> 'active' then return atum_private.company_work_state_refusal(d.state); end if;
  v_authority := atum_private.company_work_authority(p_actor, d.id);
  if v_authority is null then return atum_private.company_work_refuse('authority_denied'); end if;
  select * into st from atum_private.company_work_statements
    where designation = d.id and designation_epoch = d.designation_epoch and link_epoch = d.link_epoch
      and expires_at_ms > floor(extract(epoch from clock_timestamp()) * 1000);
  if not found or d.last_sync_at is null or d.last_sync_at < clock_timestamp() - interval '90 seconds'
    or not exists (select 1 from atum_private.device_services v where v.device_service_id = d.device_service_id
      and v.state = 'active' and v.enrollment_epoch = d.enrollment_epoch) then
    return atum_private.company_work_refuse('host_unavailable');
  end if;
  select admission_epoch into v_inc from atum_private.company_memberships where company = p_company and member = p_actor;
  return jsonb_build_object('ok', true,
    'sub', atum_private.company_member_ref(p_company, p_actor), 'role', v_role, 'authority', v_authority,
    'company', p_company, 'cgen', w.generation, 'inc', v_inc,
    'host', jsonb_build_object('id', d.device_service_id, 'epoch', d.enrollment_epoch, 'link', d.link_epoch),
    'designation', jsonb_build_object('id', d.id, 'epoch', d.designation_epoch, 'agen', d.agen),
    'env', d.environment_id,
    'client', jsonb_build_object('kind', v_kind, 'id', p_client, 'epoch', p_client_epoch, 'jkt', p_verified_key_id),
    'endpoint', st.endpoint, 'serverTime', floor(extract(epoch from clock_timestamp()))::bigint);
end $$;

-- Everything a redemption re-evaluates now (§6.3 step 5), as a refusal code or null. The caller holds the
-- workspace, device and designation locks.
create function atum_private.company_work_ticket_check(
  a atum_private.company_work_actions, d atum_private.company_work_designations, p_link bigint
) returns text
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
begin
  if d.state <> 'active' then
    return case d.state when 'suspended' then 'host_suspended' when 'released' then 'host_released' else 'host_unknown' end;
  end if;
  if a.designation_epoch <> d.designation_epoch or a.agen <> d.agen
    or a.host_device is distinct from d.device_service_id or a.host_epoch is distinct from d.enrollment_epoch
    or a.link_epoch <> d.link_epoch or p_link <> d.link_epoch
    or a.cgen is distinct from (select w.generation from atum_private.company_workspaces w where w.principal = d.company)
    or a.inc is distinct from (select m.admission_epoch from atum_private.company_memberships m
      where m.company = d.company and m.member = a.actor and m.state = 'active') then
    return 'stale_binding';
  end if;
  if a.actor is null or coalesce(atum_private.company_work_authority(a.actor, d.id), 'read') = 'read' then
    return 'authority_denied';
  end if;
  if atum_private.company_work_client(a.actor, a.client_id, a.client_epoch, a.client_key_id) is null then
    return 'device_not_registered';
  end if;
  return null;
end $$;

-- Ticket issue (§6.3 step 2). `p_action` is the action payload whose canonical bytes the Shell verified under the
-- exact registered key `p_verified_key_id`; `p_digest` is the SHA-256 of those bytes. Actor, member reference,
-- role, authority, client kind and the issue time are taken here. `AllowOnce` and `Answer` are reserved kinds.
create function atum.company_work_ticket_issue(
  p_actor uuid, p_company uuid, p_kind text, p_action jsonb, p_digest text, p_verified_key_id text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  c_uuid constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  c_hex constant text := '^[0-9a-f]{64}$';
  a atum_private.company_work_actions;
  d atum_private.company_work_designations;
  st atum_private.company_work_statements;
  w atum_private.company_workspaces;
  v_role text; v_kind text; v_authority text; v_gate text; v_ref text;
  v_client uuid; v_action uuid; v_inc bigint; v_iat bigint;
  v_now timestamptz := clock_timestamp();
begin
  if p_actor is null or p_company is null or p_kind is null
    or p_kind not in ('Reply', 'Deny', 'Stop', 'AllowOnce', 'Answer') then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  -- G-ACP HOLD: refused before anything is read or written.
  if p_kind in ('AllowOnce', 'Answer') then return atum_private.company_work_refuse('kind_not_enabled'); end if;
  if p_action is null or jsonb_typeof(p_action) is distinct from 'object' or coalesce(p_digest, '') !~ c_hex
    or p_verified_key_id is null
    or exists (select 1 from jsonb_object_keys(p_action) k where k not in ('actionId', 'company', 'designation', 'host',
      'env', 'cgen', 'inc', 'client', 'thread', 'iat', 'exp', 'messageId', 'textSha256', 'request', 'evidenceSha256',
      'cause', 'run'))
    or coalesce(p_action->>'actionId', '') !~ c_uuid or p_action->>'company' is distinct from p_company::text
    or coalesce(p_action#>>'{designation,id}', '') !~ c_uuid
    or coalesce(p_action#>>'{designation,epoch}', '') !~ '^[1-9][0-9]{0,15}$'
    or coalesce(p_action#>>'{designation,agen}', '') !~ '^[0-9]{1,16}$'
    or coalesce(p_action#>>'{host,id}', '') !~ c_uuid or coalesce(p_action#>>'{host,epoch}', '') !~ '^[1-9][0-9]{0,8}$'
    or coalesce(p_action#>>'{host,link}', '') !~ '^[1-9][0-9]{0,15}$'
    or coalesce(p_action->>'env', '') !~ c_uuid or coalesce(p_action->>'cgen', '') !~ '^[0-9]{1,16}$'
    or coalesce(p_action->>'inc', '') !~ '^[0-9]{1,16}$'
    or coalesce(p_action#>>'{client,id}', '') !~ c_uuid or coalesce(p_action#>>'{client,epoch}', '') !~ '^[1-9][0-9]{0,8}$'
    or coalesce(p_action#>>'{client,jkt}', '') !~ '^[A-Za-z0-9_-]{43}$'
    or p_action#>>'{client,keyPurpose}' is null or p_action#>>'{client,keyPurpose}' not in ('identity', 'approval')
    or not atum_private.company_work_opaque_ok(p_action->>'thread')
    or coalesce(p_action->>'iat', '') !~ '^[0-9]{1,12}$' or coalesce(p_action->>'exp', '') !~ '^[0-9]{1,12}$'
    or (p_action->>'exp')::bigint <> (p_action->>'iat')::bigint + 120
    or (p_kind = 'Reply') is distinct from (coalesce(p_action->>'messageId', '') ~ c_uuid and coalesce(p_action->>'textSha256', '') ~ c_hex)
    or (p_kind = 'Deny') is distinct from (atum_private.company_work_opaque_ok(p_action->>'request'))
    or (p_kind = 'Deny' and (not (p_action ? 'evidenceSha256') or not (p_action ? 'cause')
      or coalesce(p_action->>'evidenceSha256', repeat('0', 64)) !~ c_hex
      or coalesce(p_action->>'cause', 'user') not in ('user', 'prompt_cancelled')))
    or (p_kind = 'Stop') is distinct from (atum_private.company_work_opaque_ok(p_action->>'run'))
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  v_client := (p_action#>>'{client,id}')::uuid; v_action := (p_action->>'actionId')::uuid;
  v_iat := (p_action->>'iat')::bigint;

  select * into w from atum_private.company_workspaces where principal = p_company for share;
  v_role := atum_private.company_work_role(p_actor, p_company);
  if v_role is null then return atum_private.company_work_refuse('not_member'); end if;
  select * into d from atum_private.company_work_designations
    where id = (p_action#>>'{designation,id}')::uuid and company = p_company;
  if not found then return atum_private.company_work_refuse('host_unknown'); end if;
  perform atum_private.company_work_lock_clients(v_client, d.device_service_id);
  select * into d from atum_private.company_work_designations where id = d.id for share;

  -- The exact key of the caller's registered device at that epoch. Every v1 kind is signed by the identity key.
  v_kind := atum_private.company_work_client(p_actor, v_client, (p_action#>>'{client,epoch}')::integer, p_verified_key_id);
  if v_kind is null then return atum_private.company_work_refuse('device_not_registered'); end if;
  if p_action#>>'{client,keyPurpose}' <> 'identity' or p_action#>>'{client,jkt}' <> p_verified_key_id then
    return atum_private.company_work_refuse('bad_signature');
  end if;

  -- The same bytes return the same ticket; different bytes under one actionId conflict.
  select * into a from atum_private.company_work_actions where client_id = v_client and action_id = v_action for update;
  if not found then
    if abs(v_iat - floor(extract(epoch from v_now))::bigint) > 60 then
      return atum_private.company_work_refuse('bad_signature');
    end if;
    if not exists (select 1 from atum_private.company_project_members pm
        where pm.company = d.company and pm.project = d.company_project and pm.member = p_actor) then
      return atum_private.company_work_refuse('no_project');
    end if;
    if d.state <> 'active' then return atum_private.company_work_state_refusal(d.state); end if;
    v_authority := atum_private.company_work_authority(p_actor, d.id);
    if coalesce(v_authority, 'read') = 'read' then return atum_private.company_work_refuse('authority_denied'); end if;
    select admission_epoch into v_inc from atum_private.company_memberships where company = p_company and member = p_actor;
    -- Every bound generation is the current one.
    if p_action#>>'{designation,epoch}' <> d.designation_epoch::text or p_action#>>'{designation,agen}' <> d.agen::text
      or p_action#>>'{host,id}' is distinct from d.device_service_id::text
      or p_action#>>'{host,epoch}' is distinct from d.enrollment_epoch::text
      or p_action#>>'{host,link}' <> d.link_epoch::text or p_action->>'env' <> d.environment_id::text
      or p_action->>'cgen' <> w.generation::text or p_action->>'inc' <> v_inc::text then
      return atum_private.company_work_refuse('stale_binding');
    end if;
    if p_kind = 'Reply' then
      v_gate := atum_private.company_work_funding_gate(p_company, null);
      if v_gate is not null then return atum_private.company_work_refuse(v_gate); end if;
    end if;
    v_ref := atum_private.company_member_ref(p_company, p_actor);
    insert into atum_private.company_work_actions(company, designation, designation_epoch, agen, cgen, inc, host_device,
        host_epoch, link_epoch, environment_id, kind, action_id, client_id, client_epoch, client_key_id, client_kind,
        key_purpose, actor, actor_ref, role, authority, thread, request, run, message_id, digest, action_iat,
        issued_at, expires_at)
      values (p_company, d.id, d.designation_epoch, d.agen, w.generation, v_inc, d.device_service_id,
        d.enrollment_epoch, d.link_epoch, d.environment_id, p_kind, v_action, v_client,
        (p_action#>>'{client,epoch}')::integer, p_verified_key_id, v_kind, 'identity', p_actor, v_ref, v_role,
        v_authority, p_action->>'thread', p_action->>'request', p_action->>'run', (p_action->>'messageId')::uuid,
        p_digest, v_iat, v_now, v_now + interval '120 seconds')
      on conflict (client_id, action_id) do nothing
      returning * into a;
    if not found then
      -- A concurrent retry won the unique key. Read its committed ticket in a fresh statement.
      select * into a from atum_private.company_work_actions where client_id = v_client and action_id = v_action for update;
      if not found then return atum_private.company_work_refuse('ticket_void'); end if;
    end if;
  end if;
  if a.digest <> p_digest or a.actor is distinct from p_actor then
    return atum_private.company_work_refuse('idempotency_conflict');
  end if;
  if a.state = 'issued' and a.expires_at <= clock_timestamp() then
    update atum_private.company_work_actions set state = 'expired' where ticket_id = a.ticket_id;
    return atum_private.company_work_refuse('ticket_expired');
  elsif a.state = 'expired' then return atum_private.company_work_refuse('ticket_expired');
  elsif a.state <> 'issued' then return atum_private.company_work_refuse('ticket_void');
  end if;
  select * into st from atum_private.company_work_statements
    where designation = d.id and designation_epoch = d.designation_epoch
      and expires_at_ms > floor(extract(epoch from v_now) * 1000);
  return jsonb_build_object('ok', true, 'ticketId', a.ticket_id, 'actionId', a.action_id, 'kind', a.kind,
    'digest', a.digest, 'issuedAt', floor(extract(epoch from a.issued_at))::bigint,
    'expiresAt', floor(extract(epoch from a.issued_at))::bigint + 120,
    'stampedAt', atum_private.company_work_ts(a.issued_at),
    'actor', jsonb_build_object('ref', a.actor_ref, 'role', a.role, 'authority', a.authority),
    'company', a.company, 'cgen', a.cgen, 'inc', a.inc,
    'host', jsonb_build_object('id', a.host_device, 'epoch', a.host_epoch, 'link', a.link_epoch),
    'designation', jsonb_build_object('id', a.designation, 'epoch', a.designation_epoch, 'agen', a.agen),
    'env', a.environment_id,
    'client', jsonb_build_object('kind', a.client_kind, 'id', a.client_id, 'epoch', a.client_epoch,
      'keyPurpose', a.key_purpose, 'jkt', a.client_key_id),
    'endpoint', st.endpoint);
end $$;

-- Redemption, the commit point (§6.3 step 5, §6.5). Nothing redeems after a revocation commits. With `p_recover`
-- a consumed ticket gets one fresh, conditional authorisation of its still-uncommitted command, or is abandoned.
create function atum.company_work_ticket_redeem(
  p_owner uuid, p_ticket uuid, p_digest text, p_recover boolean, p_proof jsonb, p_verified_key_id text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.company_work_actions;
  d atum_private.company_work_designations;
  g jsonb;
  v_client uuid;
  v_fail text;
  v_outcome text;
begin
  if p_ticket is null or coalesce(p_digest, '') !~ '^[0-9a-f]{64}$' or p_recover is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  select client_id into v_client from atum_private.company_work_actions where ticket_id = p_ticket;
  g := atum_private.company_work_host_gate(p_owner, p_proof, 'company_work_ticket_redeem', p_verified_key_id, false, false, v_client);
  if not (g->>'ok')::boolean then return g; end if;
  select * into d from atum_private.company_work_designations where id = (g->>'designation')::uuid;
  select * into a from atum_private.company_work_actions where ticket_id = p_ticket for update;
  if not found or a.designation <> d.id then return atum_private.company_work_refuse('ticket_void'); end if;
  if a.digest <> p_digest then return atum_private.company_work_refuse('bad_signature'); end if;
  if a.state = 'expired' then return atum_private.company_work_refuse('ticket_expired'); end if;
  if a.state not in ('issued', 'redeemed') or (a.state = 'redeemed' and not p_recover) then
    return atum_private.company_work_refuse('ticket_void');
  end if;
  v_fail := atum_private.company_work_ticket_check(a, d, (p_proof->>'linkEpoch')::bigint);
  if a.state = 'issued' then
    if a.expires_at <= clock_timestamp() then
      update atum_private.company_work_actions set state = 'expired' where ticket_id = a.ticket_id;
      return atum_private.company_work_refuse('ticket_expired');
    end if;
    if v_fail is not null then
      update atum_private.company_work_actions set state = 'refused', state_reason = v_fail where ticket_id = a.ticket_id;
      return atum_private.company_work_refuse(v_fail);
    end if;
    update atum_private.company_work_actions set state = 'redeemed', redeemed_at = clock_timestamp()
      where ticket_id = a.ticket_id returning * into a;
    insert into atum_private.company_work_host_refs(designation, member_ref)
      values (d.id, a.actor_ref) on conflict do nothing;
    v_outcome := 'redeemed';
  elsif v_fail is null and a.redeemed_at >= clock_timestamp() - interval '120 seconds' then
    v_outcome := 'go';
  else
    update atum_private.company_work_actions set state = 'abandoned', state_reason = coalesce(v_fail, 'recover_expired')
      where ticket_id = a.ticket_id returning * into a;
    v_outcome := 'abandoned';
  end if;
  return jsonb_build_object('ok', true, 'outcome', v_outcome, 'ticketId', a.ticket_id, 'actionId', a.action_id,
    'kind', a.kind, 'actor', jsonb_build_object('ref', a.actor_ref, 'role', a.role, 'authority', a.authority),
    'redeemedAt', atum_private.company_work_ts(a.redeemed_at));
end $$;

-- Settlement (§6.3 step 7): the host's reported outcome and time are stored as reported; `settled_at` is the
-- server's receipt time. A retry returns the stored report.
create function atum.company_work_ticket_settle(
  p_owner uuid, p_ticket uuid, p_outcome text, p_reported_at timestamptz, p_proof jsonb, p_verified_key_id text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.company_work_actions;
  g jsonb;
begin
  if p_ticket is null or p_reported_at is null or p_outcome is null or p_outcome not in
    ('started', 'queued', 'denied', 'stopped', 'already_resolved', 'not_executed', 'failed', 'unknown') then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  g := atum_private.company_work_host_gate(p_owner, p_proof, 'company_work_ticket_settle', p_verified_key_id, false, false);
  if not (g->>'ok')::boolean then return g; end if;
  select * into a from atum_private.company_work_actions where ticket_id = p_ticket for update;
  if not found or a.designation <> (g->>'designation')::uuid or a.state not in ('redeemed', 'abandoned') then
    return atum_private.company_work_refuse('ticket_void');
  end if;
  if a.settled_at is null then
    update atum_private.company_work_actions
      set host_reported_outcome = p_outcome, host_reported_at = p_reported_at, settled_at = clock_timestamp()
      where ticket_id = a.ticket_id returning * into a;
  end if;
  return jsonb_build_object('ok', true, 'ticketId', a.ticket_id, 'settled', true,
    'settledAt', atum_private.company_work_ts(a.settled_at), 'hostReportedOutcome', a.host_reported_outcome,
    'hostReportedAt', atum_private.company_work_ts(a.host_reported_at));
end $$;

-- ── 5. Company payer: runs, grants, per-call admission, settlement (§7.3) ────────────────────────────────────────

-- Grant delivery, separate from the reservation. Under the run row lock: an open run at the current epoch whose
-- start checks hold gets a NEW grant from 32 random bytes; its digest replaces the stored one and the earlier
-- grant stops working. Nothing is derived. A closing, settled or superseded run answers that state with no grant.
create function atum_private.company_work_grant_deliver(p_run uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.company_work_runs;
  d atum_private.company_work_designations;
  v_state text;
  v_grant text;
begin
  select * into r from atum_private.company_work_runs where id = p_run for update;
  select * into d from atum_private.company_work_designations where id = r.designation;
  v_state := r.state;
  if r.designation_epoch <> d.designation_epoch then
    perform atum_private.company_work_run_begin_close(r.id, 'superseded');
    v_state := 'superseded';
  elsif r.state = 'open' then
    if d.state = 'active' and r.expires_at > clock_timestamp()
      and exists (select 1 from atum_private.company_work_settings s where s.company = r.company and s.enabled)
      and exists (select 1 from atum_private.company_funding_policy f
        where f.company = r.company and f.enabled and f.revision = r.policy_revision)
      and not exists (select 1 from atum_private.hermes_payer_stops ps where ps.payer = r.company) then
      v_grant := atum_private.b64u(extensions.gen_random_bytes(32));
      update atum_private.company_work_runs
        set superseded_grant_digests = case when grant_digest is null then superseded_grant_digests
              else (superseded_grant_digests || grant_digest)[greatest(cardinality(superseded_grant_digests) - 6, 1):] end,
            grant_digest = encode(extensions.digest(convert_to(v_grant, 'UTF8'), 'sha256'), 'hex'),
            grant_generation = grant_generation + 1
        where id = r.id returning * into r;
    else
      perform atum_private.company_work_run_begin_close(r.id, 'start_check');
      v_state := 'closing';
    end if;
  end if;
  return jsonb_build_object('ok', true, 'reservationId', r.id, 'ceilingMicroProtons', r.ceiling, 'state', v_state,
    'grant', v_grant, 'grantGeneration', greatest(r.grant_generation, 1),
    'expiresAt', atum_private.company_work_ts(r.expires_at));
end $$;

-- Run open, through the start gate (§6.5, §7.3). As separate statements, in this order: the funding policy row
-- exclusively; then the run lookup, so a replay is recognised under the lock and adds no capacity check, hold or
-- daily entry; then the start checks, one hold of the run's ceiling on the company ledger, the run row, and the
-- grant. Run opens for one company are serial, so the daily pool cannot be oversubscribed.
create function atum.company_work_run_open(
  p_owner uuid, p_thread text, p_run text, p_origin jsonb, p_ceiling bigint, p_proof jsonb, p_verified_key_id text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.company_work_actions;
  d atum_private.company_work_designations;
  r atum_private.company_work_runs;
  pol atum_private.company_funding_policy;
  s atum_private.company_work_settings;
  g jsonb; h jsonb;
  v_policy boolean;
  v_origin uuid;
  v_gate text;
  v_hold_key text;
begin
  if not atum_private.company_work_opaque_ok(p_thread) or not atum_private.company_work_opaque_ok(p_run)
    or p_ceiling is null or p_ceiling < 1 or p_ceiling > 9007199254740991
    or p_origin is null or jsonb_typeof(p_origin) is distinct from 'object'
    or p_origin->>'kind' is null or p_origin->>'kind' not in ('ticket', 'host_local')
    or (p_origin->>'kind' = 'ticket') is distinct from
      (coalesce(p_origin->>'ticketId', '') ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
    or exists (select 1 from jsonb_object_keys(p_origin) k where k not in ('kind', 'ticketId'))
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  v_origin := (p_origin->>'ticketId')::uuid;
  g := atum_private.company_work_host_gate(p_owner, p_proof, 'company_work_run_open', p_verified_key_id, false, false);
  if not (g->>'ok')::boolean then return g; end if;
  select * into d from atum_private.company_work_designations where id = (g->>'designation')::uuid;

  select * into pol from atum_private.company_funding_policy where company = d.company for update;
  v_policy := found;
  select * into r from atum_private.company_work_runs where designation = d.id and run = p_run;
  if found then
    if r.thread <> p_thread or r.ceiling <> p_ceiling or r.origin_ticket is distinct from v_origin then
      return atum_private.company_work_refuse('idempotency_conflict');
    end if;
    return atum_private.company_work_grant_deliver(r.id);
  end if;

  if d.state <> 'active' then return atum_private.company_work_state_refusal(d.state); end if;
  select * into s from atum_private.company_work_settings where company = d.company;
  if not found or not s.enabled then return atum_private.company_work_refuse('host_suspended'); end if;
  if v_origin is not null then
    -- A queued reply is authorised again when it starts: the originating actor, at the current epoch.
    select * into a from atum_private.company_work_actions where ticket_id = v_origin for share;
    if not found or a.designation <> d.id or a.kind <> 'Reply' or a.state <> 'redeemed' or a.thread <> p_thread
      or a.designation_epoch <> d.designation_epoch
      or a.inc is distinct from (select admission_epoch from atum_private.company_memberships
        where company = d.company and member = a.actor and state = 'active') then
      return atum_private.company_work_refuse('ticket_void');
    end if;
    if a.actor is null or coalesce(atum_private.company_work_authority(a.actor, d.id), 'read') = 'read' then
      return atum_private.company_work_refuse('authority_denied');
    end if;
  end if;
  if not v_policy then return atum_private.company_work_refuse('funding_unavailable'); end if;
  v_gate := atum_private.company_work_funding_gate(d.company, p_ceiling);
  if v_gate is not null then return atum_private.company_work_refuse(v_gate); end if;
  begin
    -- Work allows 256 characters. ledger._replay caps the entire operation key at 200.
    v_hold_key := 'company-work-run:' || d.id::text || ':' || p_run;
    if length(v_hold_key) > 200 then
      v_hold_key := 'company-work-run-sha256:' || d.id::text || ':' || ledger._fingerprint(to_jsonb(p_run));
    end if;
    h := ledger._hold(d.company, p_ceiling, 'usage', v_hold_key,
      atum_private.company_ledger_accounts(d.company));
  exception when others then
    if sqlerrm in ('ledger_insufficient_protons', 'ledger_unknown_principal', 'matrix_denied') then
      return atum_private.company_work_refuse('funding_unavailable');
    end if;
    raise;
  end;
  insert into atum_private.company_work_runs(company, designation, designation_epoch, thread, run, origin_ticket, hold,
      ceiling, policy_revision, switch_revision, expires_at)
    values (d.company, d.id, d.designation_epoch, p_thread, p_run, v_origin, (h->>'hold')::uuid, p_ceiling,
      pol.revision, s.revision, clock_timestamp() + interval '24 hours')
    returning * into r;
  return atum_private.company_work_grant_deliver(r.id);
end $$;

create function atum_private.company_work_run_json(r atum_private.company_work_runs) returns jsonb
language sql stable set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('ok', true, 'reservationId', r.id, 'state', r.state,
    'callDeadline', atum_private.company_work_ts(r.call_deadline),
    'chargedMicroProtons', r.charged, 'releasedMicroProtons', r.released,
    'settledAt', atum_private.company_work_ts(r.settled_at))
$$;

-- Close from the host when the run ends (§7.3): the one close procedure. A retry returns the stored result.
create function atum.company_work_run_close(
  p_owner uuid, p_reservation uuid, p_reason text, p_proof jsonb, p_verified_key_id text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.company_work_runs;
  g jsonb;
begin
  if p_reservation is null or p_reason is null
    or p_reason not in ('completed', 'stopped', 'failed', 'withdrawn', 'host_shutdown') then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  g := atum_private.company_work_host_gate(p_owner, p_proof, 'company_work_run_close', p_verified_key_id, false, false);
  if not (g->>'ok')::boolean then return g; end if;
  select * into r from atum_private.company_work_runs where id = p_reservation for update;
  if not found or r.designation <> (g->>'designation')::uuid then
    return atum_private.company_work_refuse('stale_binding');
  end if;
  perform atum_private.company_work_run_begin_close(r.id, p_reason);
  return atum_private.company_work_run_json(atum_private.company_work_run_finish(r.id));
end $$;

-- Scheduled every minute (`atum-company-work-runs`): expired runs move to `closing`, runs past their call deadline
-- (or with every call charged) settle, unredeemed tickets past their life expire, old nonces are dropped.
create function atum.company_work_runs_sweep(p_limit integer default 200) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r record;
  v_closed integer := 0; v_settled integer := 0; v_expired integer := 0;
  v_limit integer := least(greatest(coalesce(p_limit, 200), 1), 1000);
begin
  for r in select id from atum_private.company_work_runs
      where state = 'open' and expires_at <= clock_timestamp()
      order by expires_at limit v_limit for update skip locked loop
    perform atum_private.company_work_run_begin_close(r.id, 'expired');
    v_closed := v_closed + 1;
  end loop;
  for r in select x.id from atum_private.company_work_runs x
      where x.state = 'closing' and (x.call_deadline <= clock_timestamp()
        or not exists (select 1 from atum_private.company_work_model_calls c where c.reservation = x.id and c.charged is null))
      order by x.call_deadline limit v_limit for update skip locked loop
    if (atum_private.company_work_run_finish(r.id)).state = 'settled' then v_settled := v_settled + 1; end if;
  end loop;
  -- Fencing writers may already hold tickets while waiting for these runs. Never wait back on them.
  with due as (
    select ticket_id from atum_private.company_work_actions
      where state = 'issued' and expires_at <= clock_timestamp() for update skip locked)
  update atum_private.company_work_actions a set state = 'expired' from due where a.ticket_id = due.ticket_id;
  get diagnostics v_expired = row_count;
  with old as (
    select device_service_id, nonce from atum_private.company_work_host_nonces
      where seen_at < clock_timestamp() - interval '10 minutes' for update skip locked)
  delete from atum_private.company_work_host_nonces n using old
    where n.device_service_id = old.device_service_id and n.nonce = old.nonce;
  return jsonb_build_object('closing', v_closed, 'settled', v_settled, 'ticketsExpired', v_expired);
end $$;

-- Per-call admission for the gateway's company Work class (§7.3). The grant digest names the run; the company is
-- read from the run row, never from the request. Nothing is cached. The daily pool and the balance gate new runs
-- only: a run spends what it reserved, and its ceiling never grows.
create function atum.company_work_model_reserve(p_grant_digest text, p_request_key text, p_alias text, p_ceiling bigint)
returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.company_work_runs;
  d atum_private.company_work_designations;
  c atum_private.company_work_model_calls;
  v_id uuid;
  v_reason text;
  v_remaining bigint;
begin
  if coalesce(p_grant_digest, '') !~ '^[0-9a-f]{64}$' or p_request_key is null or length(p_request_key) not between 1 and 200
    or p_alias is null or length(p_alias) not between 1 and 200 or p_ceiling is null or p_ceiling < 1
    or p_ceiling > 9007199254740991 then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  select id into v_id from atum_private.company_work_runs where grant_digest = p_grant_digest;
  if found then
    select * into r from atum_private.company_work_runs where id = v_id for update;
  end if;
  if r.id is null or r.grant_digest is distinct from p_grant_digest then
    if exists (select 1 from atum_private.company_work_runs x where x.superseded_grant_digests @> array[p_grant_digest]) then
      return jsonb_build_object('state', 'denied', 'reason', 'grant_superseded');
    end if;
    return jsonb_build_object('state', 'denied', 'reason', 'grant_unknown');
  end if;
  if r.state <> 'open' then return jsonb_build_object('state', 'denied', 'reason', 'reservation_closed'); end if;
  select * into d from atum_private.company_work_designations where id = r.designation;
  v_reason := case
    when r.expires_at <= clock_timestamp() then 'reservation_closed'
    when d.state <> 'active' or d.designation_epoch <> r.designation_epoch
      or not exists (select 1 from atum_private.company_work_settings s where s.company = r.company and s.enabled)
      then 'host_suspended'
    when not exists (select 1 from atum_private.company_funding_policy f
      where f.company = r.company and f.enabled and f.revision = r.policy_revision) then 'funding_unavailable'
    when exists (select 1 from atum_private.hermes_payer_stops ps where ps.payer = r.company) then 'payer_stopped'
    end;
  if v_reason is not null then
    -- The run closes; its hold is settled by the close procedure, never here.
    perform atum_private.company_work_run_begin_close(r.id, case v_reason when 'reservation_closed' then 'expired' else v_reason end);
    return jsonb_build_object('state', 'denied', 'reason', v_reason);
  end if;
  if d.last_sync_at is null or d.last_sync_at < clock_timestamp() - interval '90 seconds' then
    return jsonb_build_object('state', 'denied', 'reason', 'host_unavailable');
  end if;
  select coalesce(r.ceiling - sum(coalesce(x.charged, x.ceiling)), r.ceiling)::bigint into v_remaining
    from atum_private.company_work_model_calls x where x.reservation = r.id;
  select * into c from atum_private.company_work_model_calls where reservation = r.id and request_key = p_request_key;
  if found then
    if c.alias <> p_alias or c.ceiling <> p_ceiling then
      return jsonb_build_object('state', 'denied', 'reason', 'request_conflict');
    end if;
  else
    if p_ceiling > v_remaining then return jsonb_build_object('state', 'denied', 'reason', 'budget_exhausted'); end if;
    insert into atum_private.company_work_model_calls(reservation, request_key, alias, ceiling)
      values (r.id, p_request_key, p_alias, p_ceiling);
    v_remaining := v_remaining - p_ceiling;
  end if;
  return jsonb_build_object('state', 'reserved', 'reservationId', r.id, 'requestKey', p_request_key,
    'payer', r.company, 'ceilingMicroProtons', p_ceiling, 'remainingMicroProtons', v_remaining);
end $$;

-- Charge from the gateway's completion path (§7.3), under the run row lock. Accepted while the run is `open` or
-- `closing`, so usage after a removal is still recorded. The 10-minute cutoff is enforced here: after the call
-- deadline the charge is not applied and the close is completed.
create function atum.company_work_model_charge(p_reservation uuid, p_request_key text, p_amount bigint) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.company_work_runs;
  c atum_private.company_work_model_calls;
  v_remaining bigint;
begin
  if p_reservation is null or p_request_key is null or length(p_request_key) not between 1 and 200
    or p_amount is null or p_amount < 0 then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  select * into r from atum_private.company_work_runs where id = p_reservation for update;
  if not found or r.state = 'settled' then
    return jsonb_build_object('state', 'denied', 'reason', 'reservation_closed');
  end if;
  if r.state = 'closing' and clock_timestamp() > r.call_deadline then
    perform atum_private.company_work_run_finish(r.id);
    return jsonb_build_object('state', 'denied', 'reason', 'reservation_closed');
  end if;
  if r.state = 'open' and r.expires_at <= clock_timestamp() then
    perform atum_private.company_work_run_begin_close(r.id, 'expired');
  end if;
  select * into c from atum_private.company_work_model_calls
    where reservation = r.id and request_key = p_request_key for update;
  if not found then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  if c.charged is not null then
    if c.charged <> p_amount then raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'request_conflict'; end if;
  else
    if p_amount > c.ceiling then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
    update atum_private.company_work_model_calls set charged = p_amount, charged_at = clock_timestamp()
      where reservation = r.id and request_key = p_request_key;
  end if;
  select (r.ceiling - coalesce(sum(coalesce(x.charged, x.ceiling)), 0))::bigint into v_remaining
    from atum_private.company_work_model_calls x where x.reservation = r.id;
  r := atum_private.company_work_run_finish(r.id);
  return jsonb_build_object('state', 'charged', 'reservationId', p_reservation, 'requestKey', p_request_key,
    'chargedMicroProtons', p_amount, 'remainingMicroProtons', v_remaining);
end $$;

-- ── 6. Cleanup obligations: claim, receipt, status (§9.3, §9.5, R4-1) ────────────────────────────────────────────
-- These three are never refused because the company is closed, and the Shell never gates them on the rollout flag.

-- Unresolved custody per home: any obligation, and no confirmed erase for that home.
create function atum_private.company_work_home_unresolved(p_home uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select exists (select 1 from atum_private.company_work_cleanup_obligations o where o.home_id = p_home)
    and not exists (select 1 from atum_private.company_work_cleanup_obligations e
      where e.home_id = p_home and e.kind = 'erase' and e.state = 'confirmed')
$$;

-- A cleanup claim, signed by the claimant's own device key and bound to its kind and transition. An erase claim
-- exists only for an erase obligation, which exists only once erase is authorised; that mark is never cleared.
create function atum.company_work_cleanup_claim(p_owner uuid, p_claim jsonb, p_verified_key_id text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  c_uuid constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  o atum_private.company_work_cleanup_obligations;
  v_home uuid; v_designation uuid; v_device uuid;
  v_transition bigint; v_epoch integer;
  v_kind text;
begin
  if p_owner is null or p_verified_key_id is null or p_claim is null or jsonb_typeof(p_claim) is distinct from 'object'
    or exists (select 1 from jsonb_object_keys(p_claim) k
      where k not in ('homeId', 'designation', 'transition', 'kind', 'claimant', 'nonce', 'iat'))
    or coalesce(p_claim->>'homeId', '') !~ c_uuid or coalesce(p_claim->>'designation', '') !~ c_uuid
    or coalesce(p_claim->>'transition', '') !~ '^[1-9][0-9]{0,15}$'
    or p_claim->>'kind' is null or p_claim->>'kind' not in ('seal', 'erase')
    or coalesce(p_claim#>>'{claimant,deviceServiceId}', '') !~ c_uuid
    or coalesce(p_claim#>>'{claimant,enrollmentEpoch}', '') !~ '^[1-9][0-9]{0,8}$'
    or coalesce(p_claim->>'nonce', '') !~ '^[A-Za-z0-9_-]{16,128}$'
    or coalesce(p_claim->>'iat', '') !~ '^[0-9]{1,12}$'
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  v_home := (p_claim->>'homeId')::uuid; v_designation := (p_claim->>'designation')::uuid;
  v_transition := (p_claim->>'transition')::bigint; v_kind := p_claim->>'kind';
  v_device := (p_claim#>>'{claimant,deviceServiceId}')::uuid;
  v_epoch := (p_claim#>>'{claimant,enrollmentEpoch}')::integer;

  perform atum_private.company_work_lock_clients(v_device);
  if not exists (select 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active')
    or not exists (select 1 from atum_private.device_services where device_service_id = v_device
      and owner_principal = p_owner and state = 'active' and enrollment_epoch = v_epoch) then
    return atum_private.company_work_refuse('device_not_registered');
  end if;
  if not exists (select 1 from atum_private.device_services
      where device_service_id = v_device and identity_key_id = p_verified_key_id)
    or abs((p_claim->>'iat')::bigint - floor(extract(epoch from clock_timestamp()))::bigint) > 60
    or not atum_private.company_work_nonce(v_device, p_claim->>'nonce') then
    return atum_private.company_work_refuse('bad_signature');
  end if;

  -- One home, one order: the designation row where one exists, then that home's obligation rows.
  perform 1 from atum_private.company_work_designations where id = v_designation for update;
  perform 1 from atum_private.company_work_cleanup_obligations where home_id = v_home order by transition, kind for update;
  select * into o from atum_private.company_work_cleanup_obligations
    where home_id = v_home and transition = v_transition and kind = v_kind;
  if not found then
    if exists (select 1 from atum_private.company_work_cleanup_obligations where home_id = v_home) then
      return atum_private.company_work_refuse('cleanup_superseded');
    end if;
    return atum_private.company_work_refuse('host_unknown');
  end if;
  if o.designation <> v_designation then return atum_private.company_work_refuse('stale_binding'); end if;
  -- It must be the current obligation for the home: not superseded, not already confirmed, no later transition,
  -- and never a seal once an erase is owed.
  if o.state in ('superseded', 'confirmed')
    or exists (select 1 from atum_private.company_work_cleanup_obligations x
      where x.home_id = v_home and (x.transition > o.transition or (o.kind = 'seal' and x.kind = 'erase'))) then
    return atum_private.company_work_refuse('cleanup_superseded');
  end if;
  if coalesce(atum_private.company_work_role(p_owner, o.company, true), 'member') not in ('owner', 'admin')
    and not coalesce(o.operator_claimant = p_owner and o.operator_claimant_device = v_device, false) then
    return atum_private.company_work_refuse('authority_denied');
  end if;
  -- The same claimant, device, kind and transition get the same claim on a retry.
  if not (o.state = 'claimed' and o.claimant = p_owner and o.claimant_device = v_device and o.claimant_epoch = v_epoch) then
    update atum_private.company_work_cleanup_obligations
      set state = 'claimed', claim_id = gen_random_uuid(), claimant = p_owner, claimant_device = v_device,
          claimant_epoch = v_epoch, claimed_at = clock_timestamp()
      where home_id = v_home and transition = v_transition and kind = v_kind returning * into o;
  end if;
  return jsonb_build_object('ok', true, 'claimId', o.claim_id, 'homeId', o.home_id, 'designation', o.designation,
    'transition', o.transition, 'kind', o.kind, 'eraseAuthorized', o.kind = 'erase', 'state', 'claimed',
    'claimedAt', atum_private.company_work_ts(o.claimed_at));
end $$;

-- A cleanup receipt, bound to its claim and signed by the claimant device named in it. A seal receipt is recorded
-- and releases nothing. Only a confirmed ERASE receipt marks the home erased, discharges every earlier obligation
-- row of that home and clears their device references (R4-1), which is what clears B1.
create function atum.company_work_cleanup_receipt(p_owner uuid, p_receipt jsonb, p_verified_key_id text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  c_uuid constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  o atum_private.company_work_cleanup_obligations;
  d atum_private.company_work_designations;
  v_home uuid; v_designation uuid; v_claim uuid; v_device uuid;
  v_transition bigint;
  v_kind text;
  v_devices uuid[];
  v_discharged jsonb := '[]'::jsonb;
  v_released boolean := false;
begin
  if p_owner is null or p_verified_key_id is null or p_receipt is null or jsonb_typeof(p_receipt) is distinct from 'object'
    or exists (select 1 from jsonb_object_keys(p_receipt) k
      where k not in ('claimId', 'homeId', 'designation', 'transition', 'kind', 'result', 'digest', 'iat'))
    or coalesce(p_receipt->>'claimId', '') !~ c_uuid or coalesce(p_receipt->>'homeId', '') !~ c_uuid
    or coalesce(p_receipt->>'designation', '') !~ c_uuid
    or coalesce(p_receipt->>'transition', '') !~ '^[1-9][0-9]{0,15}$'
    or coalesce(p_receipt->>'digest', '') !~ '^[0-9a-f]{64}$'
    or coalesce(p_receipt->>'iat', '') !~ '^[0-9]{1,12}$'
    or (p_receipt->>'kind', p_receipt->>'result') not in (('seal', 'sealed'), ('erase', 'erased'))
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  v_home := (p_receipt->>'homeId')::uuid; v_designation := (p_receipt->>'designation')::uuid;
  v_claim := (p_receipt->>'claimId')::uuid; v_transition := (p_receipt->>'transition')::bigint;
  v_kind := p_receipt->>'kind';

  select claimant_device into v_device from atum_private.company_work_cleanup_obligations
    where home_id = v_home and transition = v_transition and kind = v_kind;
  perform atum_private.company_work_lock_clients(v_device);
  select * into d from atum_private.company_work_designations where id = v_designation for update;
  perform 1 from atum_private.company_work_cleanup_obligations where home_id = v_home order by transition, kind for update;
  select * into o from atum_private.company_work_cleanup_obligations
    where home_id = v_home and transition = v_transition and kind = v_kind;
  if not found then return atum_private.company_work_refuse('host_unknown'); end if;
  if o.designation <> v_designation then return atum_private.company_work_refuse('stale_binding'); end if;

  if o.state = 'confirmed' and o.claim_id = v_claim then
    -- A lost acknowledgement is repaired by the same receipt.
    if o.receipt_digest <> p_receipt->>'digest' then return atum_private.company_work_refuse('idempotency_conflict'); end if;
  else
    if o.state <> 'claimed' or o.claim_id is distinct from v_claim then
      return atum_private.company_work_refuse('cleanup_superseded');
    end if;
    if o.claimant is distinct from p_owner then return atum_private.company_work_refuse('authority_denied'); end if;
    -- Signed by the claimant's device, never by the old host key.
    if not exists (select 1 from atum_private.device_services where device_service_id = o.claimant_device
        and owner_principal = p_owner and state = 'active' and enrollment_epoch = o.claimant_epoch
        and identity_key_id = p_verified_key_id) then
      return atum_private.company_work_refuse('bad_signature');
    end if;
    update atum_private.company_work_cleanup_obligations
      set state = 'confirmed', receipt_digest = p_receipt->>'digest', confirmed_at = clock_timestamp()
      where home_id = v_home and transition = v_transition and kind = v_kind returning * into o;
    if v_kind = 'erase' then
      select array_agg(distinct x) into v_devices from (
        select device_service_id as x from atum_private.company_work_cleanup_obligations
          where home_id = v_home and device_service_id is not null
        union select d.device_service_id where d.device_service_id is not null) t;
      update atum_private.company_work_cleanup_obligations
        set discharged_at = coalesce(discharged_at, clock_timestamp()), device_service_id = null
        where home_id = v_home;
      if d.id is not null then
        update atum_private.company_work_designations
          set state = 'erased', suspend_reason = null, erased_at = clock_timestamp(), updated_at = clock_timestamp()
          where id = d.id;
        delete from atum_private.company_work_statements where designation = d.id;
        delete from atum_private.company_work_host_refs where designation = d.id;
        delete from atum_private.company_work_sync_changes where designation = d.id and kind = 'member_erased';
        perform atum_private.company_work_change(d.id);
        -- An operator-authorised claimant who is not an owner or admin is recorded as `operator`.
        perform atum_private.company_work_event(d.id, 'erased', d.designation_epoch,
          case when atum_private.company_work_role(p_owner, o.company, true) in ('owner', 'admin')
            then atum_private.company_work_role(p_owner, o.company, true) else 'operator' end);
      end if;
      perform atum_private.company_work_rd7_sync(x) from unnest(coalesce(v_devices, '{}'::uuid[])) x;
    end if;
  end if;
  if v_kind = 'erase' then
    v_released := true;
    select coalesce(jsonb_agg(t.transition order by t.transition), '[]'::jsonb) into v_discharged
      from (select distinct transition from atum_private.company_work_cleanup_obligations
        where home_id = v_home and transition <= v_transition) t;
  end if;
  return jsonb_build_object('ok', true, 'claimId', o.claim_id, 'homeId', o.home_id, 'designation', o.designation,
    'transition', o.transition, 'kind', o.kind, 'result', p_receipt->>'result', 'custodyReleased', v_released,
    'dischargedTransitions', v_discharged, 'confirmedAt', atum_private.company_work_ts(o.confirmed_at));
end $$;

-- Content-free status for a Mac that still has a custody lock (§9.5).
create function atum.company_work_cleanup_status(p_owner uuid, p_home uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  o atum_private.company_work_cleanup_obligations;
  d atum_private.company_work_designations;
begin
  if p_owner is null or p_home is null then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  if not exists (select 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active') then
    raise exception 'matrix_denied';
  end if;
  if exists (select 1 from atum_private.company_work_cleanup_obligations
      where home_id = p_home and kind = 'erase' and state = 'confirmed') then
    return jsonb_build_object('ok', true, 'homeId', p_home, 'status', 'none', 'pendingTransition', null, 'pendingKind', null);
  end if;
  select * into o from atum_private.company_work_cleanup_obligations
    where home_id = p_home and kind = 'erase' order by transition desc limit 1;
  if found then
    return jsonb_build_object('ok', true, 'homeId', p_home, 'status', 'erase_required',
      'pendingTransition', o.transition, 'pendingKind', 'erase');
  end if;
  select * into d from atum_private.company_work_designations where home_id = p_home;
  if not found or d.state in ('abandoned', 'erased') then
    return jsonb_build_object('ok', true, 'homeId', p_home, 'status', 'none', 'pendingTransition', null, 'pendingKind', null);
  end if;
  select * into o from atum_private.company_work_cleanup_obligations
    where home_id = p_home and kind = 'seal' and state in ('pending', 'claimed') order by transition desc limit 1;
  return jsonb_build_object('ok', true, 'homeId', p_home, 'status', 'resumable',
    'pendingTransition', o.transition, 'pendingKind', o.kind);
end $$;

-- Closure runbook (§9.5): a company with no members. Authorises one named person and device to claim.
create function atum.company_work_cleanup_authorize_operator(
  p_home uuid, p_transition bigint, p_kind text, p_claimant uuid, p_claimant_device uuid, p_operator text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  o atum_private.company_work_cleanup_obligations;
begin
  if p_home is null or p_transition is null or p_kind is null or p_kind not in ('seal', 'erase')
    or p_claimant is null or p_claimant_device is null or coalesce(btrim(p_operator), '') = '' or length(p_operator) > 200 then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform atum_private.company_work_lock_clients(p_claimant_device);
  if not exists (select 1 from atum.principals where id = p_claimant and kind = 'human' and state = 'active')
    or not exists (select 1 from atum_private.device_services where device_service_id = p_claimant_device
      and owner_principal = p_claimant and state = 'active') then
    return atum_private.company_work_refuse('device_not_registered');
  end if;
  select * into o from atum_private.company_work_cleanup_obligations
    where home_id = p_home and transition = p_transition and kind = p_kind for update;
  if not found then return atum_private.company_work_refuse('host_unknown'); end if;
  if o.state in ('superseded', 'confirmed') then return atum_private.company_work_refuse('cleanup_superseded'); end if;
  update atum_private.company_work_cleanup_obligations
    set operator_claimant = p_claimant, operator_claimant_device = p_claimant_device, operator = p_operator,
        operator_authorized_at = clock_timestamp()
    where home_id = p_home and transition = p_transition and kind = p_kind;
  return jsonb_build_object('ok', true, 'homeId', p_home, 'transition', p_transition, 'kind', p_kind);
end $$;

-- ── 7. Retention and company erase (§9.6) ────────────────────────────────────────────────────────────────────────

-- Scheduled hourly (`atum-company-work-retention`): action rows go 180 days after issue, so an idle company is
-- pruned too. Cleanup obligations are never subject to it.
create function atum.company_work_retention(p_batch integer default 5000) returns integer
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_actions integer;
  v_batch integer := least(greatest(coalesce(p_batch, 5000), 1), 50000);
begin
  with old as (
    select ticket_id from atum_private.company_work_actions
      where issued_at < clock_timestamp() - interval '180 days'
      order by issued_at limit v_batch for update skip locked)
  delete from atum_private.company_work_actions a using old where a.ticket_id = old.ticket_id;
  get diagnostics v_actions = row_count;
  delete from atum_private.company_work_requests where created_at < clock_timestamp() - interval '180 days';
  return v_actions;
end $$;

-- Final company erase (§9.6), a separate operator event after retirement and after every Work run is settled.
-- It deletes the company's Work records and never a cleanup obligation: for every home without a confirmed erase
-- receipt, confirmed seals included, it sets the erase mark and leaves or creates a pending erase obligation.
-- Financial ledger operations stay in ledger.* as financial records.
create function atum.company_work_erase_company(p_company uuid, p_operator text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.company_work_designations;
  v_homes integer := 0; v_owed integer := 0; v_actions integer; v_runs integer;
begin
  if p_company is null or coalesce(btrim(p_operator), '') = '' or length(p_operator) > 200 then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is not null for update;
  if not found then return atum_private.company_work_refuse('stale_binding'); end if;
  if exists (select 1 from atum_private.company_work_runs where company = p_company and state <> 'settled') then
    return atum_private.company_work_refuse('cleanup_required');
  end if;
  for d in select * from atum_private.company_work_designations where company = p_company order by id for update loop
    v_homes := v_homes + 1;
    if d.state = 'active' then
      perform atum_private.company_work_leave_active(d.id, 'suspended', 'company_closed', 'operator');
    end if;
    perform 1 from atum_private.company_work_cleanup_obligations where home_id = d.home_id order by transition, kind for update;
    if not exists (select 1 from atum_private.company_work_cleanup_obligations
        where home_id = d.home_id and kind = 'erase' and state = 'confirmed') then
      perform atum_private.company_work_mark_erase(d.id, null, 'operator');
      v_owed := v_owed + 1;
    end if;
  end loop;
  -- Defensive: a run that a suspension above just moved to `closing` aborts the whole erase.
  if exists (select 1 from atum_private.company_work_runs where company = p_company and state <> 'settled') then
    raise exception 'company_work_runs_unsettled' using errcode = 'PT409', detail = 'cleanup_required';
  end if;
  delete from atum_private.company_work_runs where company = p_company;
  get diagnostics v_runs = row_count;
  delete from atum_private.company_work_actions where company = p_company;
  get diagnostics v_actions = row_count;
  delete from atum_private.company_work_requests q
    where q.result #>> '{designation,company}' = p_company::text;
  -- The project binding ends here. C1 stays until the surviving obligation is discharged.
  delete from atum_private.work_phone_company_claims where company_principal = p_company;
  delete from atum_private.company_work_designations where company = p_company;
  delete from atum_private.company_work_settings where company = p_company;
  return jsonb_build_object('ok', true, 'company', p_company, 'homes', v_homes, 'eraseObligations', v_owed,
    'actionsDeleted', v_actions, 'runsDeleted', v_runs);
end $$;

-- ── 8. Member S10 (§9.4) ─────────────────────────────────────────────────────────────────────────────────────────

-- Called from account_deletion_erase_principal. company_member_refs survives S10, so the ledger loses the
-- principal AND the member reference, client ID and key ID. Designation history names nobody by construction.
-- A second pass changes nothing.
create function atum_private.company_work_erase_principal(p_principal uuid) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r record;
  v_seq bigint;
  v_devices uuid[];
begin
  if p_principal is null then raise exception 'matrix_invalid' using errcode = '22023'; end if;
  select coalesce(array_agg(device_service_id), '{}'::uuid[]) into v_devices
    from atum_private.device_services where owner_principal = p_principal;

  -- The host holds the member ref in its own records: one `member_erased` notice per live designation.
  for r in select h.designation, h.member_ref
      from atum_private.company_work_host_refs h
      join atum_private.company_member_refs m on m.member_ref = h.member_ref
      join atum_private.company_work_designations d on d.id = h.designation and d.company = m.company
      where m.member = p_principal and d.state not in ('abandoned', 'erased')
      order by d.id for update of d loop
    delete from atum_private.company_work_host_refs where designation = r.designation and member_ref = r.member_ref;
    if not found then continue; end if;
    update atum_private.company_work_designations set head_seq = head_seq + 1 where id = r.designation
      returning head_seq into v_seq;
    insert into atum_private.company_work_sync_changes(designation, seq, kind, member_ref)
      values (r.designation, v_seq, 'member_erased', r.member_ref);
  end loop;
  update atum_private.company_work_actions
    set actor = null, actor_ref = null, actor_erased = true, client_id = null, client_key_id = null
    where actor = p_principal;
  update atum_private.company_work_actions set client_id = null, client_key_id = null
    where client_id = any(v_devices);
  update atum_private.company_work_actions set host_device = null where host_device = any(v_devices);

  update atum_private.company_work_settings set set_by = null where set_by = p_principal;
  update atum_private.company_work_designations
    set custodian = case when custodian = p_principal then null else custodian end,
        designated_by = case when designated_by = p_principal then null else designated_by end,
        member_authority_set_by = case when member_authority_set_by = p_principal then null else member_authority_set_by end,
        released_by = case when released_by = p_principal then null else released_by end,
        erase_requested_by = case when erase_requested_by = p_principal then null else erase_requested_by end,
        device_service_id = case when device_service_id = any(v_devices) then null else device_service_id end,
        enrollment_epoch = case when device_service_id = any(v_devices) then null else enrollment_epoch end
    where custodian = p_principal or designated_by = p_principal or member_authority_set_by = p_principal
      or released_by = p_principal or erase_requested_by = p_principal or device_service_id = any(v_devices);
  delete from atum_private.company_work_statements where device_service_id = any(v_devices);

  -- An open claim by the deleted person is voided and the obligation returns to `pending`.
  update atum_private.company_work_cleanup_obligations
    set state = 'pending', claim_id = null, claimant = null, claimant_device = null, claimant_epoch = null, claimed_at = null
    where state = 'claimed' and (claimant = p_principal or claimant_device = any(v_devices));
  update atum_private.company_work_cleanup_obligations
    set claimant = null, claimant_device = null, claimant_epoch = null
    where claimant = p_principal or claimant_device = any(v_devices);
  update atum_private.company_work_cleanup_obligations
    set operator_claimant = null, operator_claimant_device = null
    where operator_claimant = p_principal or operator_claimant_device = any(v_devices);
  -- S10 revoked the device and replaces its keys, so the block no longer needs the reference.
  update atum_private.company_work_cleanup_obligations set device_service_id = null
    where device_service_id = any(v_devices);
  perform atum_private.company_work_rd7_sync(x) from unnest(v_devices) x;

  delete from atum_private.company_work_host_nonces
    where device_service_id = any(v_devices)
      or device_service_id in (select phone_id from atum_private.work_phones where owner_principal = p_principal);
  delete from atum_private.company_work_requests where device_service_id = any(v_devices);
  delete from atum.rate_limits where bucket like 'company-work:' || p_principal::text || ':%';
end $$;

-- ── 9. Triggers, all downstream (§6.5, §9.1, §9.6) ───────────────────────────────────────────────────────────────
-- They write designation, obligation, statement, ticket, run and sync rows only. None touches the workspace row,
-- a device row or the ledger, and none raises the workspace generation.

-- Structural invariants of a home: stable identity, a one-way erase mark, monotonic epochs, final states.
create function atum_private.company_work_designation_guard() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if new.id <> old.id or new.home_id <> old.home_id or new.company <> old.company
    or new.company_project <> old.company_project then
    raise exception 'company_work_designation_identity_is_stable';
  end if;
  if old.erase_authorized_at is not null and new.erase_authorized_at is distinct from old.erase_authorized_at then
    raise exception 'company_work_erase_mark_is_one_way';
  end if;
  if new.designation_epoch < old.designation_epoch or new.agen < old.agen then
    raise exception 'company_work_epochs_are_monotonic';
  end if;
  if (old.state = 'erased' and new.state <> 'erased')
    or (old.state = 'abandoned' and new.state not in ('abandoned', 'erased')) then
    raise exception 'company_work_final_state';
  end if;
  return new;
end $$;
create trigger company_work_designation_guard
  before update on atum_private.company_work_designations
  for each row execute function atum_private.company_work_designation_guard();

-- Membership state, incarnation or role changed (the 0636 shape, plus role).
create function atum_private.company_work_membership_changed() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d record;
  v_member uuid := coalesce(new.member, old.member);
  v_company uuid := coalesce(new.company, old.company);
  v_active boolean := tg_op <> 'DELETE' and new.state = 'active';
begin
  if tg_op = 'UPDATE' and new.state is not distinct from old.state
    and new.admission_epoch is not distinct from old.admission_epoch and new.role is not distinct from old.role then
    return null;
  end if;
  for d in select x.id, x.custodian, x.company_project, x.state from atum_private.company_work_designations x
      where x.company = v_company and x.state in ('active', 'suspended', 'released') order by x.id for update loop
    if tg_op <> 'INSERT' and (not v_active or new.admission_epoch is distinct from old.admission_epoch) then
      update atum_private.company_work_actions set state = 'void', state_reason = 'membership'
        where designation = d.id and actor = v_member and state = 'issued';
    end if;
    if d.custodian = v_member and d.state = 'active' and (not v_active
        or new.admission_epoch is distinct from old.admission_epoch
        or coalesce(atum_private.company_work_role(v_member, v_company), 'member') not in ('owner', 'admin')) then
      -- No one is assigned in the custodian's place.
      perform atum_private.company_work_leave_active(d.id, 'suspended', 'custodian_lost', 'system');
    elsif d.custodian = v_member or exists (select 1 from atum_private.company_project_members pm
        where pm.company = v_company and pm.project = d.company_project and pm.member = v_member) then
      perform atum_private.company_work_change(d.id);
    end if;
  end loop;
  return null;
end $$;
create trigger company_work_membership_changed
  after insert or delete or update of state, admission_epoch, role on atum_private.company_memberships
  for each row execute function atum_private.company_work_membership_changed();

-- The audience of the designated project changed.
create function atum_private.company_work_project_member_changed() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d record;
  v_member uuid := case when tg_op = 'DELETE' then old.member else new.member end;
  v_company uuid := case when tg_op = 'DELETE' then old.company else new.company end;
  v_project uuid := case when tg_op = 'DELETE' then old.project else new.project end;
begin
  for d in select x.id, x.custodian, x.state from atum_private.company_work_designations x
      where x.company = v_company and x.company_project = v_project
        and x.state in ('active', 'suspended', 'released') order by x.id for update loop
    if tg_op = 'DELETE' then
      update atum_private.company_work_actions set state = 'void', state_reason = 'project_membership'
        where designation = d.id and actor = v_member and state = 'issued';
      if d.custodian = v_member and d.state = 'active' then
        perform atum_private.company_work_leave_active(d.id, 'suspended', 'custodian_lost', 'system');
        continue;
      end if;
    end if;
    perform atum_private.company_work_change(d.id);
  end loop;
  return null;
end $$;
create trigger company_work_project_member_changed
  after insert or delete on atum_private.company_project_members
  for each row execute function atum_private.company_work_project_member_changed();

-- Company retirement or a change of owner (the 0582 precedent).
create function atum_private.company_work_workspace_changed() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d record;
begin
  for d in select x.id, x.custodian, x.state from atum_private.company_work_designations x
      where x.company = new.principal and x.state in ('active', 'suspended', 'released') order by x.id for update loop
    if new.retired_at is not null and old.retired_at is null then
      if d.state = 'active' then
        perform atum_private.company_work_leave_active(d.id, 'suspended', 'company_closed', 'system');
      end if;
      update atum_private.company_work_actions set state = 'void', state_reason = 'company_closed'
        where designation = d.id and state = 'issued';
    elsif new.owner is distinct from old.owner then
      if d.state = 'active' and d.custodian = old.owner
        and coalesce(atum_private.company_work_role(d.custodian, new.principal), 'member') not in ('owner', 'admin') then
        perform atum_private.company_work_leave_active(d.id, 'suspended', 'custodian_lost', 'system');
      else
        perform atum_private.company_work_change(d.id);
      end if;
    end if;
  end loop;
  return null;
end $$;
create trigger company_work_workspace_changed
  after update of retired_at, owner on atum_private.company_workspaces
  for each row execute function atum_private.company_work_workspace_changed();

-- A device was revoked, rotated or re-keyed (beside the existing Work trigger of 0524). As the designated host:
-- the designation is suspended `custodian_lost`. As a teammate's client: its unredeemed tickets are voided.
create function atum_private.company_work_device_changed() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d record;
begin
  -- Step 4 before step 6: the designation first, then tickets.
  for d in select x.id from atum_private.company_work_designations x
      where x.device_service_id = new.device_service_id and x.state = 'active' order by x.id for update loop
    perform atum_private.company_work_leave_active(d.id, 'suspended', 'custodian_lost', 'system');
  end loop;
  update atum_private.company_work_actions set state = 'void', state_reason = 'client_device'
    where client_id = new.device_service_id and state = 'issued';
  return null;
end $$;
create trigger company_work_device_changed
  after update of state, enrollment_epoch, identity_key_id on atum_private.device_services
  for each row
  when (old.state is distinct from new.state or old.enrollment_epoch is distinct from new.enrollment_epoch
    or old.identity_key_id is distinct from new.identity_key_id)
  execute function atum_private.company_work_device_changed();

-- A teammate's phone was revoked, rotated or deleted.
create function atum_private.company_work_phone_changed() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  -- 0641 deletes the phone before the 0646 S10 hook can resolve its ID by owner.
  if tg_op = 'DELETE' then
    delete from atum_private.company_work_host_nonces where device_service_id = old.phone_id;
  end if;
  update atum_private.company_work_actions set state = 'void', state_reason = 'client_device'
    where client_id = old.phone_id and state = 'issued';
  return null;
end $$;
create trigger company_work_phone_changed
  after delete or update of state, epoch, identity_key_id on atum_private.work_phones
  for each row execute function atum_private.company_work_phone_changed();

-- ── 10. Work owns settlement of its holds (§7.3, Astra R2 P0 A) ──────────────────────────────────────────────────
-- Both generic stale jobs skip a hold that belongs to a Work run, by the guarded replace of 0457: the predecessor
-- body is stored and the marker is asserted exactly once.
do $$
declare
  r record;
  v_body text;
  c_marker constant text := 'order by candidate.created_at';
  c_guard constant text := 'and not exists(select 1 from atum_private.company_work_runs work_run where work_run.hold=candidate.id) ';
begin
  for r in select * from (values
    ('release_stale', 'ledger.release_stale_holds(interval,integer)'),
    ('settle_stale', 'ledger.settle_stale_usage_hold(interval)')
  ) t(name, signature) loop
    select pg_get_functiondef(p.oid) into v_body from pg_proc p where p.oid = to_regprocedure(r.signature);
    if position('company_work_runs' in v_body) > 0 then
      raise exception '0646 stale-job exclusion already present in %', r.signature;
    end if;
    if length(v_body) - length(replace(v_body, c_marker, '')) <> length(c_marker) then
      raise exception '0646 marker drift in %', r.signature;
    end if;
    insert into atum_private.company_work_predecessors(name, signature, ddl, body_md5)
      select r.name, r.signature, v_body, md5(p.prosrc) from pg_proc p where p.oid = to_regprocedure(r.signature);
    execute replace(v_body, c_marker, c_guard || c_marker);
  end loop;
end $$;

-- S10 registration, after 0644's hook (the 0636 method).
do $$
declare
  v_body text;
  c_marker constant text := 'perform atum_private.drive_write_erase_principal(p);';
  c_injection constant text := 'perform atum_private.company_work_erase_principal(p);';
  c_signature constant text := 'atum_private.account_deletion_erase_principal(uuid,uuid,text)';
begin
  v_body := pg_get_functiondef(c_signature::regprocedure);
  if position(c_injection in v_body) > 0 then
    raise exception '0646 account deletion erasure already registered';
  end if;
  if length(v_body) - length(replace(v_body, c_marker, '')) <> length(c_marker) then
    raise exception '0646 account deletion erasure predecessor drift';
  end if;
  insert into atum_private.company_work_predecessors(name, signature, ddl, body_md5)
    select 'erase_principal', c_signature, v_body, md5(p.prosrc) from pg_proc p where p.oid = c_signature::regprocedure;
  execute replace(v_body, c_marker, c_marker || E'\n ' || c_injection);
end $$;

-- ── 11. Scheduled jobs (the 0236 pattern) ────────────────────────────────────────────────────────────────────────
-- Registration is asserted wherever cron.job exists, because a CI step may stub only cron.schedule.
do $$
declare
  j record;
  v_job bigint;
begin
  if to_regclass('cron.job') is not null and to_regprocedure('cron.schedule(text,text,text)') is not null then
    for j in select * from (values
      ('atum-company-work-runs', '* * * * *', 'select atum.company_work_runs_sweep()'),
      ('atum-company-work-retention', '17 * * * *', 'select atum.company_work_retention()')
    ) t(jobname, schedule, command) loop
      select jobid into v_job from cron.job where jobname = j.jobname limit 1;
      if v_job is not null then perform cron.unschedule(v_job); end if;
      perform cron.schedule(j.jobname, j.schedule, j.command);
      if not exists (select 1 from cron.job where jobname = j.jobname) then
        raise exception '0646 scheduled job % was not registered', j.jobname;
      end if;
    end loop;
  end if;
end $$;

-- ── 12. Grants ───────────────────────────────────────────────────────────────────────────────────────────────────
-- Every function is service_role only, except the two the gateway's database login calls, which are granted as the
-- existing cloud reserve and charge functions are (0158): reserve to service_role and ledger_service, charge to
-- ledger_service. Internal helpers have no grant at all.
do $$
declare
  f record;
begin
  for f in select p.oid::regprocedure as sig, n.nspname, p.proname
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where (n.nspname in ('atum', 'atum_private') and p.proname like 'company\_work\_%')
        or (n.nspname = 'atum_private' and p.proname in ('work_device_company_host', 'work_project_company_claim')) loop
    execute format('revoke all on function %s from public, anon, authenticated, service_role, ledger_service, '
      || 'atum_drive_ingress, atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner', f.sig);
    if f.nspname = 'atum' and f.proname = 'company_work_model_charge' then
      execute format('grant execute on function %s to ledger_service', f.sig);
    elsif f.nspname = 'atum' and f.proname = 'company_work_model_reserve' then
      execute format('grant execute on function %s to service_role, ledger_service', f.sig);
    elsif f.nspname = 'atum' then
      execute format('grant execute on function %s to service_role', f.sig);
    end if;
  end loop;
end $$;

notify pgrst, 'reload schema';
commit;
