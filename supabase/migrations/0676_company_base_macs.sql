-- REQ-TEAMSPACE-SIMPLE-BASE-01 · Slice S3 · Migration 0676
-- "Use this computer as the base for {Company}": one Company Base Mac authority row per company,
-- cleared-epoch tombstones, full-envelope nonce replay protection, one-time short-lived turn grants,
-- and same-transaction revocation triggers.
--
-- Standing Rule 1 (client-trust invariant):
--   * Every new table lives in atum_private with RLS enabled and zero direct grants.
--   * Every new function is SECURITY DEFINER with SET search_path = '' and fully schema-qualified names.
--   * Zero raw credentials are returned to client status/set/clear replies; credential_ref is a Shell-sealed
--     AES-256-GCM envelope wiped to NULL on clear/revocation.
--   * Every atum.* RPC has EXECUTE revoked from PUBLIC/anon/authenticated/non-service roles and granted to
--     service_role only; every atum_private.* helper has EXECUTE revoked from all non-owner roles.
--   * App Review freeze (0672): atum_private.company_rollout_is_held(company, actor) fails closed on every RPC.
--   * 0028 hash allowlist: zero digest()/hmac()/md5()/sha*() calls in atum.* functions.
--   * Personal Work (0592) and Company Work (0646) remain completely untouched and strictly separate.
--
-- Rollback: supabase/rollbacks/0676_company_base_macs.down.sql
begin;
set local lock_timeout = '5s';

-- ── 0. Guards ────────────────────────────────────────────────────────────────────────────────
do $guard$
begin
  if pg_catalog.to_regclass('atum_private.company_base_macs') is not null
    or pg_catalog.to_regclass('atum_private.company_base_mac_tombstones') is not null
    or pg_catalog.to_regclass('atum_private.company_base_mac_nonces') is not null
    or pg_catalog.to_regclass('atum_private.company_base_mac_grants') is not null then
    raise exception '0676 is already applied';
  end if;
  if pg_catalog.to_regclass('atum_private.company_workspaces') is null
    or pg_catalog.to_regclass('atum_private.company_memberships') is null
    or pg_catalog.to_regclass('atum_private.device_services') is null
    or pg_catalog.to_regclass('atum_private.company_agent_rooms') is null
    or pg_catalog.to_regclass('atum_private.company_turns') is null
    or pg_catalog.to_regprocedure('atum_private.company_rollout_is_held(uuid,uuid)') is null
    or pg_catalog.to_regprocedure('atum_private.company_turn_begin_close(uuid,text)') is null
    or pg_catalog.to_regprocedure('atum_private.work_uuid_ok(text)') is null then
    raise exception '0676 requires 0166, 0180, 0524, 0655, and 0672';
  end if;
end $guard$;

-- ── 1. Tables ────────────────────────────────────────────────────────────────────────────────

-- One authoritative Base Mac binding per company. Monotonic epoch increments on every set/replace/clear.
create table atum_private.company_base_macs (
  company_id uuid primary key references atum_private.company_workspaces(principal) on delete restrict,
  epoch bigint not null default 1 check (epoch between 1 and 9007199254740991),
  state text not null check (state in ('active', 'cleared')),
  device_service_id uuid references atum_private.device_services(device_service_id) on delete set null,
  enrollment_epoch integer check (enrollment_epoch is null or enrollment_epoch >= 1),
  enrollment_id text check (enrollment_id is null or enrollment_id ~ '^[A-Za-z0-9:._-]{1,128}$'),
  environment_id uuid,
  environment_key_sha256 text check (environment_key_sha256 is null or environment_key_sha256 ~ '^[0-9a-f]{64}$'),
  endpoint text check (endpoint is null or (pg_catalog.length(endpoint) between 12 and 255 and endpoint ~ '^https://[a-z0-9.-]+$')),
  custodian_principal uuid references atum.principals(id) on delete set null,
  -- Shell-sealed AES-256-GCM envelope bound via AAD to company/device/enrollment/environment/epoch/endpoint/expiry.
  -- Never returned by status/set/clear RPCs; wiped to NULL on clear/revocation.
  credential_ref text check (
    credential_ref is null
    or (pg_catalog.length(credential_ref) between 58 and 10966
      and credential_ref ~ '^v1\.[A-Za-z0-9_-]{16}\.[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]+$')
  ),
  credential_key_version integer check (credential_key_version is null or credential_key_version >= 1),
  expires_at timestamptz,
  last_heartbeat_at timestamptz,
  clear_reason text check (clear_reason is null or clear_reason in (
    'manual_clear', 'replaced', 'custodian_role_lost', 'custodian_departed',
    'custodian_deleted', 'company_retired', 'device_revoked', 'device_rotated',
    'device_reassigned', 'expired'
  )),
  updated_by uuid references atum.principals(id) on delete set null,
  updated_at timestamptz not null default pg_catalog.clock_timestamp(),
  check (
    (state = 'active'
      and device_service_id is not null
      and enrollment_epoch is not null
      and enrollment_id is not null
      and environment_id is not null
      and environment_key_sha256 is not null
      and endpoint is not null
      and custodian_principal is not null
      and credential_ref is not null
      and credential_key_version is not null
      and expires_at is not null
      and clear_reason is null)
    or
    (state = 'cleared'
      and credential_ref is null
      and credential_key_version is null
      and clear_reason is not null)
  )
);
create index company_base_macs_device on atum_private.company_base_macs(device_service_id)
  where state = 'active';
create index company_base_macs_custodian on atum_private.company_base_macs(custodian_principal)
  where state = 'active';

-- Cleared-epoch tombstones: immutable record of every cleared/replaced/revoked epoch.
create table atum_private.company_base_mac_tombstones (
  company_id uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  epoch bigint not null check (epoch between 1 and 9007199254740991),
  device_service_id uuid,
  enrollment_id text,
  environment_id uuid,
  custodian_principal uuid,
  reason text not null check (reason in (
    'manual_clear', 'replaced', 'custodian_role_lost', 'custodian_departed',
    'custodian_deleted', 'company_retired', 'device_revoked', 'device_rotated',
    'device_reassigned', 'expired'
  )),
  cleared_by uuid references atum.principals(id) on delete set null,
  cleared_at timestamptz not null default pg_catalog.clock_timestamp(),
  primary key (company_id, epoch)
);

-- Nonce replay ledger bound to the complete signed proof envelope.
create table atum_private.company_base_mac_nonces (
  company_id uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete cascade,
  nonce text not null check (nonce ~ '^[A-Za-z0-9_-]{22,128}$'),
  operation text not null check (operation in ('company_base_mac_set', 'company_base_mac_clear')),
  enrollment_id text not null check (enrollment_id ~ '^[A-Za-z0-9:._-]{1,128}$'),
  expected_epoch bigint not null check (expected_epoch between 0 and 9007199254740991),
  endpoint text not null check (pg_catalog.length(endpoint) between 12 and 255 and endpoint ~ '^https://[a-z0-9.-]+$'),
  body_digest text not null check (body_digest ~ '^[0-9a-f]{64}$'),
  expires_at timestamptz not null,
  created_at timestamptz not null default pg_catalog.clock_timestamp(),
  primary key (company_id, device_service_id, nonce)
);
create index company_base_mac_nonces_expires on atum_private.company_base_mac_nonces(expires_at);

-- One-time, short-lived, online-redeemed turn inference grants bound to company/agent/room/generation/device/epoch/model/input.
create table atum_private.company_base_mac_grants (
  grant_id uuid primary key default pg_catalog.gen_random_uuid(),
  -- SHA-256 hex of the random opaque token minted by Shell; raw token is never stored.
  token_digest text not null unique check (token_digest ~ '^[0-9a-f]{64}$'),
  company_id uuid not null references atum_private.company_workspaces(principal) on delete restrict,
  agent_id uuid not null references atum.principals(id) on delete restrict,
  room_incarnation uuid not null,
  process_generation bigint not null check (process_generation between 0 and 9007199254740991),
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete cascade,
  enrollment_id text not null check (enrollment_id ~ '^[A-Za-z0-9:._-]{1,128}$'),
  enrollment_epoch integer not null check (enrollment_epoch >= 1),
  environment_id uuid not null,
  epoch bigint not null check (epoch between 1 and 9007199254740991),
  model text not null check (pg_catalog.length(pg_catalog.btrim(model)) between 1 and 200 and model ~ '^[A-Za-z0-9._:/-]+$'),
  input_digest text not null check (input_digest ~ '^[0-9a-f]{64}$'),
  turn_id uuid not null unique references atum_private.company_turns(id) on delete cascade,
  state text not null default 'issued' check (state in ('issued', 'redeemed', 'revoked', 'expired')),
  revoke_reason text,
  cancel_requested_at timestamptz,
  issued_at timestamptz not null default pg_catalog.clock_timestamp(),
  expires_at timestamptz not null,
  redeemed_at timestamptz,
  revoked_at timestamptz,
  check (expires_at > issued_at and expires_at <= issued_at + interval '120 seconds'),
  check ((state = 'redeemed') = (redeemed_at is not null)),
  check ((state = 'revoked') = (revoked_at is not null)),
  check (state <> 'revoked' or revoke_reason is not null),
  check (cancel_requested_at is null or revoke_reason is not null)
);
create index company_base_mac_grants_company_epoch
  on atum_private.company_base_mac_grants(company_id, epoch, state);
create index company_base_mac_grants_active
  on atum_private.company_base_mac_grants(company_id, state)
  where state in ('issued', 'redeemed');
create index company_base_mac_grants_device_active
  on atum_private.company_base_mac_grants(device_service_id, state)
  where state in ('issued', 'redeemed');

do $rls$
declare t text;
begin
  foreach t in array array[
    'company_base_macs',
    'company_base_mac_tombstones',
    'company_base_mac_nonces',
    'company_base_mac_grants'
  ] loop
    execute pg_catalog.format('alter table atum_private.%I enable row level security', t);
    execute pg_catalog.format(
      'revoke all on atum_private.%I from public, anon, authenticated, service_role, ledger_service, '
      || 'atum_drive_ingress, atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner',
      t
    );
  end loop;
end $rls$;

-- ── 2. Internal Helpers ──────────────────────────────────────────────────────────────────────

create function atum_private.company_base_mac_ts(p_ts timestamptz) returns text
language sql immutable security definer set search_path = '' as $$
  select case when p_ts is null then null
    else pg_catalog.to_char(p_ts at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') end
$$;

create function atum_private.company_base_mac_role(
  p_actor uuid,
  p_company uuid,
  p_allow_retired boolean default false
) returns text
language sql stable security definer set search_path = '' as $$
  select case when w.owner = p_actor then 'owner' else m.role end
  from atum_private.company_workspaces w
  join atum_private.company_memberships m
    on m.company = w.principal and m.member = p_actor
  join atum.principals h
    on h.id = m.member
  where w.principal = p_company
    and (p_allow_retired or w.retired_at is null)
    and m.state = 'active'
    and h.kind = 'human'
    and h.state = 'active'
$$;

-- Metadata-only status projection. NEVER emits credential_ref or credential_key_version.
create function atum_private.company_base_mac_status_json(
  p_company uuid,
  p_row atum_private.company_base_macs,
  p_heartbeat_max_age_seconds integer default 300
) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_expired boolean;
  v_heartbeat_fresh boolean;
  v_ready boolean;
begin
  if p_row.company_id is null then
    return pg_catalog.jsonb_build_object(
      'companyId', p_company,
      'state', 'unset',
      'epoch', 0,
      'ready', false,
      'expired', false,
      'heartbeatFresh', false,
      'deviceServiceId', null,
      'enrollmentEpoch', null,
      'enrollmentId', null,
      'environmentId', null,
      'environmentKeySha256', null,
      'endpoint', null,
      'custodianPrincipal', null,
      'expiresAt', null,
      'lastHeartbeatAt', null,
      'clearReason', null,
      'updatedBy', null,
      'updatedAt', null
    );
  end if;

  v_expired := (p_row.state = 'active' and p_row.expires_at <= v_now);
  v_heartbeat_fresh := (
    p_row.state = 'active'
    and not v_expired
    and p_row.last_heartbeat_at is not null
    and p_row.last_heartbeat_at >= v_now - pg_catalog.make_interval(secs => greatest(1, p_heartbeat_max_age_seconds))
  );
  v_ready := (p_row.state = 'active' and not v_expired and v_heartbeat_fresh);

  return pg_catalog.jsonb_build_object(
    'companyId', p_row.company_id,
    'state', p_row.state,
    'epoch', p_row.epoch,
    'ready', v_ready,
    'expired', v_expired,
    'heartbeatFresh', v_heartbeat_fresh,
    'deviceServiceId', case when p_row.state = 'active' then p_row.device_service_id else null end,
    'enrollmentEpoch', case when p_row.state = 'active' then p_row.enrollment_epoch else null end,
    'enrollmentId', case when p_row.state = 'active' then p_row.enrollment_id else null end,
    'environmentId', case when p_row.state = 'active' then p_row.environment_id else null end,
    'environmentKeySha256', case when p_row.state = 'active' then p_row.environment_key_sha256 else null end,
    'endpoint', case when p_row.state = 'active' then p_row.endpoint else null end,
    'custodianPrincipal', case when p_row.state = 'active' then p_row.custodian_principal else null end,
    'expiresAt', case when p_row.state = 'active' then atum_private.company_base_mac_ts(p_row.expires_at) else null end,
    'lastHeartbeatAt', case when p_row.state = 'active' then atum_private.company_base_mac_ts(p_row.last_heartbeat_at) else null end,
    'clearReason', p_row.clear_reason,
    'updatedBy', p_row.updated_by,
    'updatedAt', atum_private.company_base_mac_ts(p_row.updated_at)
  );
end $$;

-- Atomic revocation core: bumps epoch, writes tombstone, wipes credential_ref, revokes issued grants,
-- flags in-flight redeemed grants for cancellation, and cancels pending base turns in company_turns.
create function atum_private.company_base_mac_revoke_internal(
  p_company uuid,
  p_reason text,
  p_actor uuid default null
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  bm atum_private.company_base_macs;
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_old_epoch bigint;
  v_new_epoch bigint;
  v_revoked_grants integer := 0;
  v_cancelled_inflight integer := 0;
  v_cancelled_turns integer := 0;
  t_rec record;
begin
  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('atum.company-base-mac:' || p_company::text, 0)
  );

  select * into bm
  from atum_private.company_base_macs
  where company_id = p_company
  for update;

  if not found or bm.state <> 'active' then
    return pg_catalog.jsonb_build_object(
      'changed', false,
      'clearedEpoch', null,
      'newEpoch', coalesce(bm.epoch, 0),
      'revokedGrants', 0,
      'cancelledInflightGrants', 0,
      'cancelledTurns', 0
    );
  end if;

  v_old_epoch := bm.epoch;
  v_new_epoch := bm.epoch + 1;

  insert into atum_private.company_base_mac_tombstones(
    company_id, epoch, device_service_id, enrollment_id, environment_id,
    custodian_principal, reason, cleared_by, cleared_at
  ) values (
    bm.company_id, v_old_epoch, bm.device_service_id, bm.enrollment_id, bm.environment_id,
    bm.custodian_principal, p_reason, p_actor, v_now
  )
  on conflict (company_id, epoch) do nothing;

  update atum_private.company_base_macs
    set epoch = v_new_epoch,
        state = 'cleared',
        credential_ref = null,
        credential_key_version = null,
        expires_at = null,
        last_heartbeat_at = null,
        clear_reason = p_reason,
        updated_by = p_actor,
        updated_at = v_now
  where company_id = p_company;

  update atum_private.company_base_mac_grants
    set state = 'revoked',
        revoked_at = v_now,
        revoke_reason = p_reason,
        cancel_requested_at = coalesce(cancel_requested_at, v_now)
  where company_id = p_company and state = 'issued';
  get diagnostics v_revoked_grants = row_count;

  update atum_private.company_base_mac_grants
    set cancel_requested_at = v_now,
        revoke_reason = coalesce(revoke_reason, p_reason)
  where company_id = p_company and state = 'redeemed' and cancel_requested_at is null;
  get diagnostics v_cancelled_inflight = row_count;

  -- Mark any pending/open company turns routed via company_base_mac for cancellation.
  for t_rec in
    select id
    from atum_private.company_turns
    where company = p_company
      and (proof->>'route' = 'company_base_mac' or proof ? 'baseMacEpoch'
        or exists (select 1 from atum_private.company_base_mac_grants g
          where g.turn_id = company_turns.id and g.company_id = p_company and g.epoch = v_old_epoch))
      and (state = 'open' or disposition in ('pending', 'reply', 'notice'))
    order by id
    for update
  loop
    perform atum_private.company_turn_begin_close(t_rec.id, 'base_mac_' || p_reason);
    update atum_private.company_turns
      set disposition = 'cancelled',
          window_expires_at = null,
          cancel_reason = 'base_mac_' || p_reason,
          notice_kind = case when admitted then null else notice_kind end,
          updated_at = v_now
    where id = t_rec.id and disposition in ('pending', 'reply', 'notice');
    v_cancelled_turns := v_cancelled_turns + 1;
  end loop;

  return pg_catalog.jsonb_build_object(
    'changed', true,
    'clearedEpoch', v_old_epoch,
    'newEpoch', v_new_epoch,
    'revokedGrants', v_revoked_grants,
    'cancelledInflightGrants', v_cancelled_inflight,
    'cancelledTurns', v_cancelled_turns
  );
end $$;

-- ── 3. Automatic Same-Transaction Revocation Triggers ────────────────────────────────────────

create function atum_private.company_base_mac_on_membership_change() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_company uuid := coalesce(new.company, old.company);
  v_member uuid := coalesce(new.member, old.member);
  v_active boolean := (tg_op <> 'DELETE' and new.state = 'active');
  v_departed boolean;
begin
  if tg_op = 'UPDATE'
    and new.state is not distinct from old.state
    and new.admission_epoch is not distinct from old.admission_epoch
    and new.role is not distinct from old.role then
    return null;
  end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('atum.company-base-mac:' || v_company::text, 0)
  );
  if not exists (
    select 1 from atum_private.company_base_macs
    where company_id = v_company and state = 'active' and custodian_principal = v_member
  ) then
    return null;
  end if;

  v_departed := (
    tg_op = 'DELETE'
    or not v_active
    or (tg_op = 'UPDATE' and new.admission_epoch is distinct from old.admission_epoch)
  );

  if v_departed then
    perform atum_private.company_base_mac_revoke_internal(v_company, 'custodian_departed', null);
  elsif coalesce(atum_private.company_base_mac_role(v_member, v_company), 'member') not in ('owner', 'admin') then
    perform atum_private.company_base_mac_revoke_internal(v_company, 'custodian_role_lost', null);
  end if;
  return null;
end $$;

create trigger z_company_base_mac_on_membership_change
  after update of state, admission_epoch, role or delete on atum_private.company_memberships
  for each row execute function atum_private.company_base_mac_on_membership_change();

create function atum_private.company_base_mac_on_workspace_change() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  bm atum_private.company_base_macs;
begin
  select * into bm
  from atum_private.company_base_macs
  where company_id = new.principal and state = 'active';
  if not found then return null; end if;

  if new.retired_at is not null and old.retired_at is null then
    perform atum_private.company_base_mac_revoke_internal(new.principal, 'company_retired', null);
  elsif new.owner is distinct from old.owner
    and bm.custodian_principal = old.owner
    and coalesce(atum_private.company_base_mac_role(old.owner, new.principal), 'member') not in ('owner', 'admin') then
    perform atum_private.company_base_mac_revoke_internal(new.principal, 'custodian_role_lost', null);
  end if;
  return null;
end $$;

create trigger z_company_base_mac_on_workspace_change
  after update of retired_at, owner on atum_private.company_workspaces
  for each row execute function atum_private.company_base_mac_on_workspace_change();

create function atum_private.company_base_mac_on_device_change() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  r record;
  v_reason text;
begin
  if tg_op = 'DELETE' then
    v_reason := 'device_revoked';
  elsif new.state <> 'active' then
    v_reason := 'device_revoked';
  elsif new.owner_principal is distinct from old.owner_principal then
    v_reason := 'device_reassigned';
  else
    v_reason := 'device_rotated';
  end if;

  for r in
    select company_id
    from atum_private.company_base_macs
    where device_service_id = old.device_service_id and state = 'active'
    order by company_id
  loop
    perform pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended('atum.company-base-mac:' || r.company_id::text, 0)
    );
    -- A concurrent replacement on another Mac may have won the lock.
    if not exists (select 1 from atum_private.company_base_macs where company_id = r.company_id
        and device_service_id = old.device_service_id and state = 'active') then continue; end if;
    perform atum_private.company_base_mac_revoke_internal(r.company_id, v_reason, null);
  end loop;

  if tg_op = 'DELETE' then return old; end if;
  return null;
end $$;

create trigger z_company_base_mac_on_device_update
  after update of state, enrollment_epoch, owner_principal, identity_key_id, identity_key_spki on atum_private.device_services
  for each row
  when (
    old.state is distinct from new.state
    or old.enrollment_epoch is distinct from new.enrollment_epoch
    or old.owner_principal is distinct from new.owner_principal
    or old.identity_key_id is distinct from new.identity_key_id
    or old.identity_key_spki is distinct from new.identity_key_spki
  )
  execute function atum_private.company_base_mac_on_device_change();

create trigger z_company_base_mac_on_device_delete
  before delete on atum_private.device_services
  for each row execute function atum_private.company_base_mac_on_device_change();

create function atum_private.company_base_mac_on_principal_delete() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  r record;
begin
  for r in
    select company_id
    from atum_private.company_base_macs
    where custodian_principal = old.id and state = 'active'
    order by company_id
  loop
    perform pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended('atum.company-base-mac:' || r.company_id::text, 0)
    );
    -- A concurrent replacement on another Mac may have won the lock.
    if not exists (select 1 from atum_private.company_base_macs where company_id = r.company_id
        and custodian_principal = old.id and state = 'active') then continue; end if;
    perform atum_private.company_base_mac_revoke_internal(r.company_id, 'custodian_deleted', null);
  end loop;
  if tg_op = 'DELETE' then return old; end if;
  return null;
end $$;

create trigger z_company_base_mac_before_principal_delete
  before delete on atum.principals for each row when (old.kind = 'human')
  execute function atum_private.company_base_mac_on_principal_delete();

create trigger z_company_base_mac_on_principal_delete
  after update of state on atum.principals
  for each row
  when (new.kind = 'human' and new.state in ('deleting', 'deleted') and old.state is distinct from new.state)
  execute function atum_private.company_base_mac_on_principal_delete();

-- ── 4. Service-Role RPCs (atum.*) ────────────────────────────────────────────────────────────

-- Read-only metadata status for an active company member. Zero raw secrets.
create function atum.company_base_mac_status(
  p_actor uuid,
  p_company uuid,
  p_heartbeat_max_age_seconds integer default 300
) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_role text;
  bm atum_private.company_base_macs;
begin
  if p_actor is null or p_company is null then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
  end if;
  if atum_private.company_rollout_is_held(p_company, p_actor) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'rollout_held');
  end if;
  v_role := atum_private.company_base_mac_role(p_actor, p_company, false);
  if v_role is null then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'authority_denied');
  end if;

  select * into bm from atum_private.company_base_macs where company_id = p_company;
  return pg_catalog.jsonb_build_object(
    'ok', true,
    'actorRole', v_role,
    'status', atum_private.company_base_mac_status_json(p_company, bm, p_heartbeat_max_age_seconds)
  );
end $$;

-- Set or replace a company's Base Mac. Requires active owner/admin, custodian's own active macOS device,
-- Shell-verified device/environment proof, replay-protected nonce, monotonic epoch fence, and sealed credential_ref.
create function atum.company_base_mac_set(
  p_actor uuid,
  p_company uuid,
  p_input jsonb,
  p_proof jsonb,
  p_verified_key_id text,
  p_credential_ref text,
  p_credential_key_version integer
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_role text;
  d atum_private.device_services;
  cur atum_private.company_base_macs;
  bm atum_private.company_base_macs;
  v_device uuid;
  v_enrollment_epoch integer;
  v_enrollment_id text;
  v_environment_id uuid;
  v_env_key_sha text;
  v_endpoint text;
  v_expected_epoch bigint;
  v_target_epoch bigint;
  v_expires_at_sec bigint;
  v_expires_at timestamptz;
  v_proof_expires_sec bigint;
  v_proof_expires timestamptz;
  v_body_digest text;
  v_nonce text;
  v_inserted integer;
  v_replaced jsonb := null;
begin
  if p_actor is null or p_company is null
    or p_input is null or pg_catalog.jsonb_typeof(p_input) <> 'object'
    or p_proof is null or pg_catalog.jsonb_typeof(p_proof) <> 'object'
    or p_verified_key_id is null or p_verified_key_id !~ '^[A-Za-z0-9_-]{43}$'
    or p_credential_ref is null
    or pg_catalog.length(p_credential_ref) not between 58 and 10966
    or p_credential_ref !~ '^v1\.[A-Za-z0-9_-]{16}\.[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]+$'
    or p_credential_key_version is null or p_credential_key_version < 1 then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
  end if;

  if (p_input - array[
      'deviceServiceId', 'enrollmentId', 'enrollmentEpoch', 'environmentId',
      'environmentKeySha256', 'endpoint', 'expectedEpoch', 'expiresAt'
    ]) <> '{}'::jsonb
    or (p_proof - array[
      'operation', 'companyId', 'deviceServiceId', 'enrollmentId', 'enrollmentEpoch',
      'environmentId', 'environmentKeySha256', 'expectedEpoch', 'endpoint', 'bodyDigest', 'nonce', 'expiresAt'
    ]) <> '{}'::jsonb then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
  end if;

  if not atum_private.work_uuid_ok(p_input->>'deviceServiceId')
    or not atum_private.work_uuid_ok(p_input->>'environmentId')
    or coalesce(p_input->>'enrollmentId', '') !~ '^[A-Za-z0-9:._-]{1,128}$'
    or coalesce(p_input->>'enrollmentEpoch', '') !~ '^[1-9][0-9]{0,8}$'
    or coalesce(p_input->>'environmentKeySha256', '') !~ '^[0-9a-f]{64}$'
    or coalesce(p_input->>'endpoint', '') !~ '^https://[a-z0-9.-]+$'
    or pg_catalog.length(p_input->>'endpoint') not between 12 and 255
    or coalesce(p_input->>'expectedEpoch', '') !~ '^(0|[1-9][0-9]{0,15})$'
    or coalesce(p_input->>'expiresAt', '') !~ '^[1-9][0-9]{0,10}$' then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
  end if;

  v_device := (p_input->>'deviceServiceId')::uuid;
  v_enrollment_epoch := (p_input->>'enrollmentEpoch')::integer;
  v_enrollment_id := p_input->>'enrollmentId';
  v_environment_id := (p_input->>'environmentId')::uuid;
  v_env_key_sha := p_input->>'environmentKeySha256';
  v_endpoint := p_input->>'endpoint';
  v_expected_epoch := (p_input->>'expectedEpoch')::bigint;
  v_expires_at_sec := (p_input->>'expiresAt')::bigint;

  if v_expected_epoch >= 9007199254740991 then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
  end if;
  v_target_epoch := v_expected_epoch + 1;
  v_expires_at := pg_catalog.to_timestamp(v_expires_at_sec);
  if v_expires_at <= v_now + interval '60 seconds'
    or v_expires_at > v_now + interval '30 days' then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid_expiry');
  end if;

  -- App Review hold check (fail closed).
  if atum_private.company_rollout_is_held(p_company, p_actor) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'rollout_held');
  end if;

  -- Lock the authority rows before the Base Mac lock, including on first set when no trigger can see a binding yet.
  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for share;
  if not found then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'authority_denied');
  end if;

  perform 1 from atum_private.company_memberships m
    join atum.principals h on h.id = m.member
    where m.company = p_company and m.member = p_actor and m.state = 'active'
      and h.kind = 'human' and h.state = 'active' for share of m, h;
  if not found then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'authority_denied');
  end if;

  v_role := atum_private.company_base_mac_role(p_actor, p_company, false);
  if v_role is null or v_role not in ('owner', 'admin') then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'authority_denied');
  end if;

  select * into d
  from atum_private.device_services
  where device_service_id = v_device
    and owner_principal = p_actor
    and state = 'active'
    and platform = 'macos'
  for share;
  if not found then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'device_not_owned');
  end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('atum.company-base-mac:' || p_company::text, 0)
  );

  v_now := pg_catalog.clock_timestamp();
  if atum_private.company_rollout_is_held(p_company, p_actor) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'rollout_held');
  end if;
  if v_expires_at <= v_now + interval '60 seconds' then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid_expiry');
  end if;
  -- Re-verify every proof claim against locked device and request.
  v_nonce := p_proof->>'nonce';
  v_body_digest := p_proof->>'bodyDigest';
  if p_proof->>'operation' is distinct from 'company_base_mac_set'
    or p_proof->>'companyId' is distinct from p_company::text
    or p_proof->>'deviceServiceId' is distinct from d.device_service_id::text
    or p_proof->>'enrollmentId' is distinct from v_enrollment_id
    or p_proof->>'enrollmentEpoch' is distinct from d.enrollment_epoch::text
    or d.enrollment_epoch <> v_enrollment_epoch
    or p_verified_key_id is distinct from d.identity_key_id
    or p_proof->>'environmentId' is distinct from v_environment_id::text
    or p_proof->>'environmentKeySha256' is distinct from v_env_key_sha
    or p_proof->>'expectedEpoch' is distinct from v_expected_epoch::text
    or p_proof->>'endpoint' is distinct from v_endpoint
    or coalesce(v_body_digest, '') !~ '^[0-9a-f]{64}$'
    or coalesce(v_nonce, '') !~ '^[A-Za-z0-9_-]{22,128}$'
    or coalesce(p_proof->>'expiresAt', '') !~ '^[1-9][0-9]{0,10}$' then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'bad_proof');
  end if;

  v_proof_expires_sec := (p_proof->>'expiresAt')::bigint;
  v_proof_expires := pg_catalog.to_timestamp(v_proof_expires_sec);
  if v_proof_expires <= v_now or v_proof_expires > v_now + interval '120 seconds' then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'bad_proof');
  end if;

  -- Prune expired nonces and record this nonce atomically.
  delete from atum_private.company_base_mac_nonces
  where company_id = p_company
    and device_service_id = d.device_service_id
    and expires_at < v_now - interval '10 minutes';

  insert into atum_private.company_base_mac_nonces(
    company_id, device_service_id, nonce, operation, enrollment_id,
    expected_epoch, endpoint, body_digest, expires_at
  ) values (
    p_company, d.device_service_id, v_nonce, 'company_base_mac_set', v_enrollment_id,
    v_expected_epoch, v_endpoint, v_body_digest, v_proof_expires
  )
  on conflict (company_id, device_service_id, nonce) do nothing;
  get diagnostics v_inserted = row_count;
  if v_inserted <> 1 then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'proof_replayed');
  end if;

  select * into cur
  from atum_private.company_base_macs
  where company_id = p_company
  for update;

  if coalesce(cur.epoch, 0) <> v_expected_epoch then
    return pg_catalog.jsonb_build_object(
      'ok', false,
      'error', 'epoch_conflict',
      'currentEpoch', coalesce(cur.epoch, 0)
    );
  end if;

  if exists (
    select 1 from atum_private.company_base_mac_tombstones
    where company_id = p_company and epoch = v_target_epoch
  ) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'epoch_conflict', 'currentEpoch', coalesce(cur.epoch, 0));
  end if;

  -- If replacing an active Base Mac, atomically tombstone old epoch, revoke grants, cancel pending base turns.
  if cur.company_id is not null and cur.state = 'active' then
    v_replaced := atum_private.company_base_mac_revoke_internal(p_company, 'replaced', p_actor);
    -- Note: revoke_internal incremented epoch from v_expected_epoch to v_expected_epoch + 1 = v_target_epoch!
    update atum_private.company_base_macs
      set state = 'active',
          device_service_id = d.device_service_id,
          enrollment_epoch = d.enrollment_epoch,
          enrollment_id = v_enrollment_id,
          environment_id = v_environment_id,
          environment_key_sha256 = v_env_key_sha,
          endpoint = v_endpoint,
          custodian_principal = p_actor,
          credential_ref = p_credential_ref,
          credential_key_version = p_credential_key_version,
          expires_at = v_expires_at,
          last_heartbeat_at = null,
          clear_reason = null,
          updated_by = p_actor,
          updated_at = v_now
    where company_id = p_company
    returning * into bm;
  elsif cur.company_id is not null then
    update atum_private.company_base_macs
      set epoch = v_target_epoch,
          state = 'active',
          device_service_id = d.device_service_id,
          enrollment_epoch = d.enrollment_epoch,
          enrollment_id = v_enrollment_id,
          environment_id = v_environment_id,
          environment_key_sha256 = v_env_key_sha,
          endpoint = v_endpoint,
          custodian_principal = p_actor,
          credential_ref = p_credential_ref,
          credential_key_version = p_credential_key_version,
          expires_at = v_expires_at,
          last_heartbeat_at = null,
          clear_reason = null,
          updated_by = p_actor,
          updated_at = v_now
    where company_id = p_company
    returning * into bm;
  else
    insert into atum_private.company_base_macs(
      company_id, epoch, state, device_service_id, enrollment_epoch, enrollment_id,
      environment_id, environment_key_sha256, endpoint, custodian_principal,
      credential_ref, credential_key_version, expires_at, last_heartbeat_at,
      clear_reason, updated_by, updated_at
    ) values (
      p_company, v_target_epoch, 'active', d.device_service_id, d.enrollment_epoch, v_enrollment_id,
      v_environment_id, v_env_key_sha, v_endpoint, p_actor,
      p_credential_ref, p_credential_key_version, v_expires_at, null,
      null, p_actor, v_now
    )
    returning * into bm;
  end if;

  return pg_catalog.jsonb_build_object(
    'ok', true,
    'status', atum_private.company_base_mac_status_json(p_company, bm),
    'replaced', v_replaced
  );
end $$;

-- Clear a company's Base Mac. Works even while the old Mac is offline.
create function atum.company_base_mac_clear(
  p_actor uuid,
  p_company uuid,
  p_expected_epoch bigint default null
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_role text;
  cur atum_private.company_base_macs;
  bm atum_private.company_base_macs;
  v_rev jsonb;
begin
  if p_actor is null or p_company is null
    or (p_expected_epoch is not null and (p_expected_epoch < 0 or p_expected_epoch > 9007199254740991)) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
  end if;
  if atum_private.company_rollout_is_held(p_company, p_actor) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'rollout_held');
  end if;

  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for share;
  if not found then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'authority_denied');
  end if;

  perform 1 from atum_private.company_memberships m
    join atum.principals h on h.id = m.member
    where m.company = p_company and m.member = p_actor and m.state = 'active'
      and h.kind = 'human' and h.state = 'active' for share of m, h;
  if not found then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'authority_denied');
  end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('atum.company-base-mac:' || p_company::text, 0)
  );

  v_role := atum_private.company_base_mac_role(p_actor, p_company, false);
  if v_role is null or v_role not in ('owner', 'admin') then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'authority_denied');
  end if;

  select * into cur from atum_private.company_base_macs where company_id = p_company for update;
  if not found then
    if p_expected_epoch is not null and p_expected_epoch <> 0 then
      return pg_catalog.jsonb_build_object('ok', false, 'error', 'epoch_conflict', 'currentEpoch', 0);
    end if;
    return pg_catalog.jsonb_build_object(
      'ok', true,
      'alreadyCleared', true,
      'status', atum_private.company_base_mac_status_json(p_company, cur)
    );
  end if;

  if p_expected_epoch is not null and cur.epoch <> p_expected_epoch then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'epoch_conflict', 'currentEpoch', cur.epoch);
  end if;

  if cur.state = 'cleared' then
    return pg_catalog.jsonb_build_object(
      'ok', true,
      'alreadyCleared', true,
      'status', atum_private.company_base_mac_status_json(p_company, cur)
    );
  end if;

  v_rev := atum_private.company_base_mac_revoke_internal(p_company, 'manual_clear', p_actor);
  select * into bm from atum_private.company_base_macs where company_id = p_company;

  return pg_catalog.jsonb_build_object(
    'ok', true,
    'alreadyCleared', false,
    'revocation', v_rev,
    'status', atum_private.company_base_mac_status_json(p_company, bm)
  );
end $$;

-- Authenticated heartbeat from the custodian's active Base Mac to keep readiness fresh.
create function atum.company_base_mac_heartbeat(
  p_actor uuid,
  p_company uuid,
  p_device_service_id uuid,
  p_enrollment_epoch integer,
  p_epoch bigint,
  p_verified_key_id text
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_now timestamptz := pg_catalog.clock_timestamp();
  bm atum_private.company_base_macs;
  d atum_private.device_services;
begin
  if p_actor is null or p_company is null or p_device_service_id is null
    or p_enrollment_epoch is null or p_enrollment_epoch < 1
    or p_epoch is null or p_epoch < 1
    or p_verified_key_id is null or p_verified_key_id !~ '^[A-Za-z0-9_-]{43}$' then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
  end if;
  if atum_private.company_rollout_is_held(p_company, p_actor) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'rollout_held');
  end if;
  if coalesce(atum_private.company_base_mac_role(p_actor, p_company, false), 'member') not in ('owner', 'admin') then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'authority_denied');
  end if;

  select * into d
  from atum_private.device_services
  where device_service_id = p_device_service_id
    and owner_principal = p_actor
    and state = 'active'
    and platform = 'macos'
    and enrollment_epoch = p_enrollment_epoch
    and identity_key_id = p_verified_key_id
  for share;
  if not found then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'bad_proof');
  end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('atum.company-base-mac:' || p_company::text, 0)
  );

  v_now := pg_catalog.clock_timestamp();
  select * into bm from atum_private.company_base_macs where company_id = p_company for update;
  if not found or bm.state <> 'active' then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'base_mac_inactive');
  end if;
  if bm.epoch <> p_epoch or bm.device_service_id <> p_device_service_id
    or bm.enrollment_epoch <> p_enrollment_epoch or bm.custodian_principal <> p_actor then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'epoch_revoked');
  end if;
  if bm.expires_at <= v_now then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'base_mac_expired');
  end if;

  update atum_private.company_base_macs
    set last_heartbeat_at = v_now,
        updated_at = v_now
  where company_id = p_company
  returning * into bm;

  return pg_catalog.jsonb_build_object(
    'ok', true,
    'status', atum_private.company_base_mac_status_json(p_company, bm)
  );
end $$;

-- A runtime selector is never evidence of an admitted turn. Reuse the S1
-- authority and room key. A shared Mac may only see its custodian's own DM.
create function atum_private.company_base_mac_turn_allowed(
  p_turn uuid, p_company uuid, p_agent uuid, p_room uuid, p_generation bigint, p_custodian uuid
) returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from atum_private.company_turns t
    join atum_private.company_agent_rooms r on r.company = t.company and r.agent = t.agent
      and r.room_id = t.room and r.id = p_room and r.status = 'open'
    join atum_private.company_funding_policy f on f.company = t.company and f.enabled and f.revision = t.policy_revision
    where t.id = p_turn and t.company = p_company and t.agent = p_agent and t.generation = p_generation
      and t.admitted and t.state = 'open' and t.disposition = 'pending' and t.expires_at > pg_catalog.clock_timestamp()
      and not atum_private.company_rollout_is_held(t.company, t.member)
      and ((r.kind = 'channel' and t.audience = 'company')
        or (r.kind = 'dm' and t.audience = 'member' and r.member = t.member and t.member = p_custodian))
      and atum_private.company_turn_authority(t) and atum_private.company_turn_room_proved(t)
      and not exists (select 1 from atum_private.hermes_payer_stops ps where ps.payer = t.company)
      and not exists (select 1 from atum_private.company_turn_calls c where c.reservation = t.id)
  )
$$;

-- Gateway reserves already serialize on company_turns. Never allow an allocation
-- after a Base grant has claimed the same turn, even after ambiguous execution.
create function atum_private.company_base_mac_guard_wallet() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from atum_private.company_base_mac_grants where turn_id = new.reservation
      and not (state = 'revoked' and redeemed_at is null
        and revoke_reason in ('base_mac_stale_heartbeat', 'base_mac_expired'))) then
    raise exception 'matrix_denied' using detail = 'base_mac_turn';
  end if;
  return new;
end $$;

create trigger company_base_mac_guard_wallet before insert on atum_private.company_turn_calls
  for each row execute function atum_private.company_base_mac_guard_wallet();

-- Mint a one-time, short-lived company-base inference grant bound to exact execution scope.
create function atum.company_base_mac_grant_mint(
  p_company uuid,
  p_agent uuid,
  p_room_incarnation uuid,
  p_process_generation bigint,
  p_model text,
  p_input_digest text,
  p_token_digest text,
  p_ttl_seconds integer default 60,
  p_turn_id uuid default null,
  p_heartbeat_max_age_seconds integer default 300
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_now timestamptz := pg_catalog.clock_timestamp();
  bm atum_private.company_base_macs;
  g atum_private.company_base_mac_grants;
begin
  if p_company is null or p_agent is null or p_room_incarnation is null
    or p_process_generation is null or p_process_generation < 0 or p_process_generation > 9007199254740991
    or p_model is null or pg_catalog.length(pg_catalog.btrim(p_model)) not between 1 and 200
    or p_model !~ '^[A-Za-z0-9._:/-]+$'
    or p_input_digest is null or p_input_digest !~ '^[0-9a-f]{64}$'
    or p_token_digest is null or p_token_digest !~ '^[0-9a-f]{64}$'
    or p_ttl_seconds is null or p_ttl_seconds not between 1 and 120
    or p_heartbeat_max_age_seconds is null or p_heartbeat_max_age_seconds not between 1 and 300 then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
  end if;

  if atum_private.company_rollout_is_held(p_company, null) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'rollout_held');
  end if;

  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for share;
  if not found then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'company_inactive');
  end if;

  select * into bm from atum_private.company_base_macs where company_id = p_company for share;
  if not found or bm.state <> 'active' then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'base_mac_inactive');
  end if;
  if exists (
    select 1 from atum_private.company_base_mac_tombstones
    where company_id = p_company and epoch = bm.epoch
  ) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'epoch_revoked');
  end if;
  if bm.expires_at <= v_now then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'base_mac_expired');
  end if;
  if bm.last_heartbeat_at is null
    or bm.last_heartbeat_at < v_now - pg_catalog.make_interval(secs => p_heartbeat_max_age_seconds) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'base_mac_stale_heartbeat');
  end if;
  if atum_private.company_rollout_is_held(p_company, bm.custodian_principal) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'rollout_held');
  end if;
  if coalesce(atum_private.company_base_mac_role(bm.custodian_principal, p_company, false), 'member') not in ('owner', 'admin') then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'custodian_invalid');
  end if;
  if not exists (
    select 1 from atum_private.device_services d
    where d.device_service_id = bm.device_service_id
      and d.owner_principal = bm.custodian_principal
      and d.state = 'active'
      and d.platform = 'macos'
      and d.enrollment_epoch = bm.enrollment_epoch
  ) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'device_inactive');
  end if;

  perform 1 from atum_private.company_turns where id = p_turn_id and company = p_company for update;
  if not found or not atum_private.company_base_mac_turn_allowed(
      p_turn_id, p_company, p_agent, p_room_incarnation, p_process_generation, bm.custodian_principal) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'grant_scope_mismatch');
  end if;
  v_now := pg_catalog.clock_timestamp();
  if bm.expires_at <= v_now or bm.last_heartbeat_at < v_now - pg_catalog.make_interval(secs => p_heartbeat_max_age_seconds) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'base_mac_stale_heartbeat');
  end if;

  insert into atum_private.company_base_mac_grants(
    token_digest, company_id, agent_id, room_incarnation, process_generation,
    device_service_id, enrollment_id, enrollment_epoch, environment_id,
    epoch, model, input_digest, turn_id, issued_at, expires_at
  ) values (
    p_token_digest, p_company, p_agent, p_room_incarnation, p_process_generation,
    bm.device_service_id, bm.enrollment_id, bm.enrollment_epoch, bm.environment_id,
    bm.epoch, p_model, p_input_digest, p_turn_id, v_now,
    v_now + pg_catalog.make_interval(secs => p_ttl_seconds)
  )
  on conflict (turn_id) do nothing
  returning * into g;
  if not found then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'grant_replayed');
  end if;

  return pg_catalog.jsonb_build_object(
    'ok', true,
    'grantId', g.grant_id,
    'companyId', g.company_id,
    'agentId', g.agent_id,
    'roomIncarnation', g.room_incarnation,
    'processGeneration', g.process_generation,
    'deviceServiceId', g.device_service_id,
    'enrollmentId', g.enrollment_id,
    'enrollmentEpoch', g.enrollment_epoch,
    'environmentId', g.environment_id,
    'environmentKeySha256', bm.environment_key_sha256,
    'epoch', g.epoch,
    'endpoint', bm.endpoint,
    'model', g.model,
    'inputDigest', g.input_digest,
    'expiresAt', atum_private.company_base_mac_ts(g.expires_at)
  );
end $$;

-- Online one-time redemption of a turn inference grant. Verifies exact bound scope and live Base Mac authority.
-- Returns sealed credentialRef to the trusted service_role broker ONLY (never exposed to clients).
create function atum.company_base_mac_grant_redeem(
  p_token_digest text,
  p_company uuid,
  p_agent uuid,
  p_room_incarnation uuid,
  p_process_generation bigint,
  p_device_service_id uuid,
  p_epoch bigint,
  p_model text,
  p_input_digest text,
  p_heartbeat_max_age_seconds integer default 300
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_now timestamptz := pg_catalog.clock_timestamp();
  g atum_private.company_base_mac_grants;
  bm atum_private.company_base_macs;
  v_fail text := null;
begin
  if p_token_digest is null or p_token_digest !~ '^[0-9a-f]{64}$'
    or p_company is null or p_agent is null or p_room_incarnation is null
    or p_process_generation is null or p_process_generation < 0
    or p_device_service_id is null or p_epoch is null or p_epoch < 1
    or p_model is null or p_input_digest is null or p_input_digest !~ '^[0-9a-f]{64}$'
    or p_heartbeat_max_age_seconds is null or p_heartbeat_max_age_seconds not between 1 and 300 then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
  end if;

  if atum_private.company_rollout_is_held(p_company, null) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'rollout_held');
  end if;

  -- Clear and replace lock the base before grants. Use the same order.
  perform 1 from atum_private.company_base_macs where company_id = p_company for share;
  select * into g
  from atum_private.company_base_mac_grants
  where token_digest = p_token_digest and company_id = p_company
  for update;
  v_now := pg_catalog.clock_timestamp();

  if not found then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'grant_not_found');
  end if;
  if g.state = 'redeemed' then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'grant_replayed');
  end if;
  if g.state = 'revoked' or g.cancel_requested_at is not null then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'grant_revoked');
  end if;
  if g.state = 'expired' or g.expires_at <= v_now then
    if g.state = 'issued' then
      update atum_private.company_base_mac_grants set state = 'expired' where grant_id = g.grant_id;
    end if;
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'grant_expired');
  end if;

  -- Exact scope check: every bound identifier must match.
  if g.company_id <> p_company
    or g.agent_id <> p_agent
    or g.room_incarnation <> p_room_incarnation
    or g.process_generation <> p_process_generation
    or g.device_service_id <> p_device_service_id
    or g.epoch <> p_epoch
    or g.model <> p_model
    or g.input_digest <> p_input_digest then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'grant_scope_mismatch');
  end if;

  -- Recheck live Base Mac authority under lock.
  if not exists (select 1 from atum_private.company_workspaces where principal = p_company and retired_at is null) then
    v_fail := 'company_inactive';
  else
    select * into bm from atum_private.company_base_macs where company_id = p_company for share;
    if not found or bm.state <> 'active' then
      v_fail := 'base_mac_inactive';
    elsif bm.epoch <> g.epoch
      or bm.device_service_id <> g.device_service_id
      or bm.enrollment_epoch <> g.enrollment_epoch
      or bm.enrollment_id <> g.enrollment_id
      or bm.environment_id <> g.environment_id
      or exists (select 1 from atum_private.company_base_mac_tombstones where company_id = p_company and epoch = g.epoch) then
      v_fail := 'epoch_revoked';
    elsif bm.expires_at <= v_now then
      v_fail := 'base_mac_expired';
    elsif bm.last_heartbeat_at is null
      or bm.last_heartbeat_at < v_now - pg_catalog.make_interval(secs => p_heartbeat_max_age_seconds) then
      v_fail := 'base_mac_stale_heartbeat';
    elsif atum_private.company_rollout_is_held(p_company, bm.custodian_principal) then
      v_fail := 'rollout_held';
    elsif coalesce(atum_private.company_base_mac_role(bm.custodian_principal, p_company, false), 'member') not in ('owner', 'admin') then
      v_fail := 'custodian_invalid';
    elsif not exists (
      select 1 from atum_private.device_services d
      where d.device_service_id = bm.device_service_id
        and d.owner_principal = bm.custodian_principal
        and d.state = 'active'
        and d.platform = 'macos'
        and d.enrollment_epoch = bm.enrollment_epoch
    ) then
      v_fail := 'device_inactive';
    end if;
  end if;

  if v_fail is null then
    perform 1 from atum_private.company_turns where id = g.turn_id for share;
    v_now := pg_catalog.clock_timestamp();
    if g.expires_at <= v_now or bm.expires_at <= v_now then
      v_fail := 'grant_expired';
    elsif bm.last_heartbeat_at < v_now - pg_catalog.make_interval(secs => p_heartbeat_max_age_seconds) then
      v_fail := 'base_mac_stale_heartbeat';
    elsif not atum_private.company_base_mac_turn_allowed(
        g.turn_id, g.company_id, g.agent_id, g.room_incarnation, g.process_generation, bm.custodian_principal) then
      v_fail := 'grant_scope_mismatch';
    end if;
  end if;
  if v_fail is not null then
    update atum_private.company_base_mac_grants
      set state = 'revoked',
          revoked_at = v_now,
          revoke_reason = v_fail,
          cancel_requested_at = v_now
    where grant_id = g.grant_id;
    return pg_catalog.jsonb_build_object('ok', false, 'error', v_fail);
  end if;

  update atum_private.company_base_mac_grants
    set state = 'redeemed',
        redeemed_at = v_now
  where grant_id = g.grant_id
  returning * into g;

  return pg_catalog.jsonb_build_object(
    'ok', true,
    'grantId', g.grant_id,
    'companyId', g.company_id,
    'agentId', g.agent_id,
    'roomIncarnation', g.room_incarnation,
    'processGeneration', g.process_generation,
    'deviceServiceId', g.device_service_id,
    'enrollmentId', g.enrollment_id,
    'enrollmentEpoch', g.enrollment_epoch,
    'environmentId', g.environment_id,
    'environmentKeySha256', bm.environment_key_sha256,
    'epoch', g.epoch,
    'endpoint', bm.endpoint,
    'model', g.model,
    'inputDigest', g.input_digest,
    'redeemedAt', atum_private.company_base_mac_ts(g.redeemed_at),
    'baseMacExpiresAtEpoch', pg_catalog.floor(extract(epoch from bm.expires_at))::bigint,
    'credentialRef', bm.credential_ref,
    'credentialKeyVersion', bm.credential_key_version
  );
end $$;

-- Explicit grant revocation (single grant or all grants for a company).
create function atum.company_base_mac_grant_revoke(
  p_company uuid,
  p_grant_id uuid default null,
  p_reason text default 'manual_revoke'
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_reason text := coalesce(nullif(pg_catalog.btrim(p_reason), ''), 'manual_revoke');
  v_revoked integer := 0;
  v_cancelled integer := 0;
begin
  if p_company is null or pg_catalog.length(v_reason) > 120 then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
  end if;

  if atum_private.company_rollout_is_held(p_company, null) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'rollout_held');
  end if;

  if p_grant_id is not null then
    update atum_private.company_base_mac_grants
      set state = 'revoked',
          revoked_at = v_now,
          revoke_reason = v_reason,
          cancel_requested_at = coalesce(cancel_requested_at, v_now)
    where company_id = p_company and grant_id = p_grant_id and state = 'issued';
    get diagnostics v_revoked = row_count;

    update atum_private.company_base_mac_grants
      set cancel_requested_at = v_now,
          revoke_reason = coalesce(revoke_reason, v_reason)
    where company_id = p_company and grant_id = p_grant_id and state = 'redeemed' and cancel_requested_at is null;
    get diagnostics v_cancelled = row_count;
  else
    update atum_private.company_base_mac_grants
      set state = 'revoked',
          revoked_at = v_now,
          revoke_reason = v_reason,
          cancel_requested_at = coalesce(cancel_requested_at, v_now)
    where company_id = p_company and state = 'issued';
    get diagnostics v_revoked = row_count;

    update atum_private.company_base_mac_grants
      set cancel_requested_at = v_now,
          revoke_reason = coalesce(revoke_reason, v_reason)
    where company_id = p_company and state = 'redeemed' and cancel_requested_at is null;
    get diagnostics v_cancelled = row_count;
  end if;

  return pg_catalog.jsonb_build_object(
    'ok', true,
    'revokedCount', v_revoked,
    'cancelledInflightCount', v_cancelled
  );
end $$;

-- Live authority check for an active/in-flight grant (before dispatch, mid-stream, or post-I/O check).
create function atum.company_base_mac_grant_check(
  p_grant_id uuid,
  p_company uuid,
  p_epoch bigint,
  p_heartbeat_max_age_seconds integer default 300
) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_now timestamptz := pg_catalog.clock_timestamp();
  g atum_private.company_base_mac_grants;
  bm atum_private.company_base_macs;
begin
  if p_grant_id is null or p_company is null or p_epoch is null or p_epoch < 1
    or p_heartbeat_max_age_seconds is null or p_heartbeat_max_age_seconds not between 1 and 300 then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
  end if;

  if atum_private.company_rollout_is_held(p_company, null) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'rollout_held');
  end if;

  select * into g from atum_private.company_base_mac_grants
  where grant_id = p_grant_id and company_id = p_company;
  if not found then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'grant_not_found');
  end if;
  if g.epoch <> p_epoch then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'epoch_revoked');
  end if;
  if g.state = 'revoked' or g.cancel_requested_at is not null then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'grant_revoked');
  end if;
  if g.state = 'expired' or g.expires_at <= v_now then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'grant_expired');
  end if;

  if not exists (select 1 from atum_private.company_workspaces where principal = p_company and retired_at is null) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'company_inactive');
  end if;

  select * into bm from atum_private.company_base_macs where company_id = p_company;
  if not found or bm.state <> 'active' then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'base_mac_inactive');
  end if;
  if bm.epoch <> p_epoch
    or bm.device_service_id <> g.device_service_id
    or bm.enrollment_epoch <> g.enrollment_epoch
    or bm.enrollment_id <> g.enrollment_id
    or bm.environment_id <> g.environment_id
    or exists (select 1 from atum_private.company_base_mac_tombstones where company_id = p_company and epoch = p_epoch) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'epoch_revoked');
  end if;
  if bm.expires_at <= v_now then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'base_mac_expired');
  end if;
  if bm.last_heartbeat_at is null
    or bm.last_heartbeat_at < v_now - pg_catalog.make_interval(secs => p_heartbeat_max_age_seconds) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'base_mac_stale_heartbeat');
  end if;
  if atum_private.company_rollout_is_held(p_company, bm.custodian_principal) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'rollout_held');
  end if;
  if coalesce(atum_private.company_base_mac_role(bm.custodian_principal, p_company, false), 'member') not in ('owner', 'admin') then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'custodian_invalid');
  end if;
  if not exists (
    select 1 from atum_private.device_services d
    where d.device_service_id = bm.device_service_id
      and d.owner_principal = bm.custodian_principal
      and d.state = 'active'
      and d.platform = 'macos'
      and d.enrollment_epoch = bm.enrollment_epoch
  ) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'device_inactive');
  end if;

  if not atum_private.company_base_mac_turn_allowed(
      g.turn_id, g.company_id, g.agent_id, g.room_incarnation, g.process_generation, bm.custodian_principal) then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'grant_scope_mismatch');
  end if;
  return pg_catalog.jsonb_build_object(
    'ok', true,
    'active', true,
    'companyId', g.company_id,
    'agentId', g.agent_id,
    'roomIncarnation', g.room_incarnation,
    'processGeneration', g.process_generation,
    'deviceServiceId', g.device_service_id,
    'grantId', g.grant_id,
    'epoch', bm.epoch,
    'state', g.state
  );
end $$;

-- ── 5. Explicit EXECUTE Grants (Standing Rule 1) ─────────────────────────────────────────────

revoke all on function
  atum_private.company_base_mac_turn_allowed(uuid, uuid, uuid, uuid, bigint, uuid),
  atum_private.company_base_mac_guard_wallet(),
  atum_private.company_base_mac_ts(timestamptz),
  atum_private.company_base_mac_role(uuid, uuid, boolean),
  atum_private.company_base_mac_status_json(uuid, atum_private.company_base_macs, integer),
  atum_private.company_base_mac_revoke_internal(uuid, text, uuid),
  atum_private.company_base_mac_on_membership_change(),
  atum_private.company_base_mac_on_workspace_change(),
  atum_private.company_base_mac_on_device_change(),
  atum_private.company_base_mac_on_principal_delete()
from public, anon, authenticated, service_role, ledger_service,
  atum_drive_ingress, atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner;

revoke all on function
  atum.company_base_mac_status(uuid, uuid, integer),
  atum.company_base_mac_set(uuid, uuid, jsonb, jsonb, text, text, integer),
  atum.company_base_mac_clear(uuid, uuid, bigint),
  atum.company_base_mac_heartbeat(uuid, uuid, uuid, integer, bigint, text),
  atum.company_base_mac_grant_mint(uuid, uuid, uuid, bigint, text, text, text, integer, uuid, integer),
  atum.company_base_mac_grant_redeem(text, uuid, uuid, uuid, bigint, uuid, bigint, text, text, integer),
  atum.company_base_mac_grant_revoke(uuid, uuid, text),
  atum.company_base_mac_grant_check(uuid, uuid, bigint, integer)
from public, anon, authenticated, ledger_service,
  atum_drive_ingress, atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner;

grant execute on function
  atum.company_base_mac_status(uuid, uuid, integer),
  atum.company_base_mac_set(uuid, uuid, jsonb, jsonb, text, text, integer),
  atum.company_base_mac_clear(uuid, uuid, bigint),
  atum.company_base_mac_heartbeat(uuid, uuid, uuid, integer, bigint, text),
  atum.company_base_mac_grant_mint(uuid, uuid, uuid, bigint, text, text, text, integer, uuid, integer),
  atum.company_base_mac_grant_redeem(text, uuid, uuid, uuid, bigint, uuid, bigint, text, text, integer),
  atum.company_base_mac_grant_revoke(uuid, uuid, text),
  atum.company_base_mac_grant_check(uuid, uuid, bigint, integer)
to service_role;

notify pgrst, 'reload schema';
commit;
