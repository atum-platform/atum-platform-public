-- REQ-MAC-CONNECTIVITY-RELIABILITY-01 Wave 1:
-- Server-owned S2 SSH tunnel liveness ledger (atum_private.ssh_device_liveness),
-- authenticated owner heartbeat RPC (atum.device_service_ssh_heartbeat), and
-- live S2 presence synthesis in atum_private.device_service_json alongside
-- 0606 work_device_liveness and legacy S1 fleet_observed_at/fleet_connected.
-- Rollback: supabase/rollbacks/0647_s2_device_presence_and_ssh_heartbeat.down.sql
begin;
set local lock_timeout = '5s';

-- 1. Server-owned S2 SSH tunnel liveness ledger (Standing Rule #1: timestamps
--    are stamped exclusively by Postgres clock_timestamp() inside SECURITY
--    DEFINER RPCs; never trusted from client payloads).
create table atum_private.ssh_device_liveness (
  device_service_id uuid primary key references atum_private.device_services(device_service_id) on delete cascade,
  enrollment_epoch integer not null check (enrollment_epoch >= 1),
  tunnel_state text not null check (tunnel_state in ('online', 'sleeping', 'offline')),
  last_heartbeat_at timestamptz not null default clock_timestamp(),
  recorded_at timestamptz not null default clock_timestamp()
);
alter table atum_private.ssh_device_liveness enable row level security;
revoke all on atum_private.ssh_device_liveness
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role,
       atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner;

create function atum_private.ssh_device_liveness_device_revoked() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  delete from atum_private.ssh_device_liveness where device_service_id = new.device_service_id;
  return null;
end $$;
revoke all on function atum_private.ssh_device_liveness_device_revoked()
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role,
       atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner;

create trigger ssh_device_liveness_device_revoked
  after update of state, enrollment_epoch, ssh_state, scopes, owner_principal on atum_private.device_services
  for each row when (
    (new.state = 'revoked' and old.state is distinct from new.state)
    or (new.enrollment_epoch is distinct from old.enrollment_epoch)
    or (old.ssh_state = 'active' and new.ssh_state is distinct from 'active')
    or (old.owner_principal is distinct from new.owner_principal)
    or ('terminal' = any(old.scopes) and not ('terminal' = any(new.scopes)))
  )
  execute function atum_private.ssh_device_liveness_device_revoked();

-- 2. Authenticated owner S2 SSH tunnel heartbeat RPC.
--    Validates exact payload shape, active human owner principal, active owned
--    device_services row at the exact enrollmentEpoch, and active native-SSH
--    enrollment (atum_private.device_native_ssh(d) is not null) before
--    recording server-timestamped liveness.
create function atum.device_service_ssh_heartbeat(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.device_services;
  v_device uuid;
  v_epoch integer;
  v_state text;
  v_now timestamptz;
  v_now_ms bigint;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object'
    or jsonb_typeof(p_input->'operation') is distinct from 'string'
    or p_input->>'operation' is distinct from 'ssh_heartbeat'
    or exists (select 1 from jsonb_object_keys(p_input) k where k not in ('operation', 'deviceServiceId', 'enrollmentEpoch', 'tunnelState'))
    or atum_private.json_uuid(p_input->'deviceServiceId') is distinct from true
    or atum_private.json_int(p_input->'enrollmentEpoch', 1, 2147483647) is null
    or jsonb_typeof(p_input->'tunnelState') is distinct from 'string'
    or coalesce(p_input->>'tunnelState', '') not in ('online', 'sleeping', 'offline')
  then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  if p_owner is null then
    raise exception 'matrix_denied';
  end if;

  v_device := (p_input->>'deviceServiceId')::uuid;
  v_epoch := (p_input->>'enrollmentEpoch')::integer;
  v_state := p_input->>'tunnelState';

  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'matrix_denied';
  end if;

  select * into d from atum_private.device_services
  where device_service_id = v_device and owner_principal = p_owner for update;
  if not found then
    raise exception 'matrix_denied';
  end if;
  if d.state <> 'active' then
    raise exception 'matrix_denied' using detail = 'revoked';
  end if;
  if d.enrollment_epoch <> v_epoch then
    raise exception 'matrix_denied' using detail = 'stale_enrollment';
  end if;
  if atum_private.device_native_ssh(d) is null then
    raise exception 'matrix_denied' using detail = 'not_eligible';
  end if;

  v_now := clock_timestamp();
  v_now_ms := floor(extract(epoch from v_now) * 1000)::bigint;

  insert into atum_private.ssh_device_liveness (
    device_service_id, enrollment_epoch, tunnel_state, last_heartbeat_at, recorded_at
  ) values (
    d.device_service_id, d.enrollment_epoch, v_state, v_now, v_now
  )
  on conflict (device_service_id) do update set
    enrollment_epoch = excluded.enrollment_epoch,
    tunnel_state = excluded.tunnel_state,
    last_heartbeat_at = excluded.last_heartbeat_at,
    recorded_at = excluded.recorded_at;

  return jsonb_build_object('ok', true, 'recordedAt', v_now_ms);
end $$;
revoke all on function atum.device_service_ssh_heartbeat(uuid, jsonb)
  from public, anon, authenticated, ledger_service, atum_drive_ingress,
       atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner;
grant execute on function atum.device_service_ssh_heartbeat(uuid, jsonb) to service_role;

-- 3. Synthesize S2 Work + SSH liveness alongside legacy S1 fleet presence in
--    atum_private.device_service_json(d), preserving every existing top-level
--    key byte-for-byte and never forging sourceProtocol or sources.
--    Pin the exact 0427 predecessor prosrc before replacing it.
do $$
begin
  if md5((select prosrc from pg_proc where oid = 'atum_private.device_service_json(atum_private.device_services)'::regprocedure))
     is distinct from 'b38df07155f4a28a8f765d544c8c34c9'
  then
    raise exception '0647 predecessor drift: atum_private.device_service_json(atum_private.device_services)';
  end if;
end $$;

create or replace function atum_private.device_service_json(d atum_private.device_services) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  with clock_now as (
    select
      now_ts,
      floor(extract(epoch from now_ts) * 1000)::bigint as now_ms
    from (select clock_timestamp() as now_ts) c
  ),
  work_live as (
    select
      floor(extract(epoch from wl.last_heartbeat_at) * 1000)::bigint as work_ms,
      (d.state = 'active' and wl.tunnel_state = 'online' and wl.last_heartbeat_at > n.now_ts - interval '90 seconds') as work_online
    from clock_now n
    join atum_private.work_routes wr
      on wr.device_service_id = d.device_service_id
     and wr.enrollment_epoch = d.enrollment_epoch
    join atum_private.work_device_liveness wl
      on wl.device_service_id = wr.device_service_id
     and wl.enrollment_epoch = d.enrollment_epoch
     and wl.route_epoch >= wr.route_epoch
     and (d.rotated_at is null or wl.last_heartbeat_at > d.rotated_at)
  ),
  ssh_live as (
    select
      floor(extract(epoch from sl.last_heartbeat_at) * 1000)::bigint as ssh_ms,
      (d.state = 'active' and sl.tunnel_state = 'online' and sl.last_heartbeat_at > n.now_ts - interval '90 seconds') as ssh_online
    from clock_now n
    join atum_private.ssh_device_liveness sl
      on sl.device_service_id = d.device_service_id
     and sl.enrollment_epoch = d.enrollment_epoch
     and (d.rotated_at is null or sl.last_heartbeat_at > d.rotated_at)
    where atum_private.device_native_ssh(d) is not null
  ),
  s1_live as (
    select
      coalesce(
        d.state = 'active'
        and d.fleet_connected
        and d.fleet_observed_at > n.now_ms - 90000
        and exists (
          select 1 from atum_private.cloud_enrollments e
          join atum_private.cloud_controllers c on c.id = e.controller
          where e.executor = d.fleet_executor
            and e.controller = d.fleet_controller
            and e.owner = d.owner_principal
            and e.state = 'active'
            and e.trust = 'trusted'
            and c.active
            and c.retired_at is null
        ),
        false
      ) as s1_online
    from clock_now n
  )
  select
    jsonb_build_object(
      'deviceServiceId', d.device_service_id,
      'displayName', d.display_name,
      'platform', d.platform,
      'identityKeyId', d.identity_key_id,
      'approvalKeyId', d.approval_key_id,
      'matrix', jsonb_build_object('deviceId', d.matrix_device_id, 'fingerprint', d.matrix_fingerprint),
      'enrollmentEpoch', d.enrollment_epoch,
      'scopes', to_jsonb(d.scopes),
      'pinnedControllerKeys', to_jsonb(d.pinned_controller_keys),
      'state', d.state,
      'revokeSeq', d.revoke_seq,
      'createdAt', floor(extract(epoch from d.created_at) * 1000),
      'rotatedAt', case when d.rotated_at is null then null else floor(extract(epoch from d.rotated_at) * 1000) end,
      'revokedAt', case when d.revoked_at is null then null else floor(extract(epoch from d.revoked_at) * 1000) end
    )
    || case
      when wl.work_ms is null and sl.ssh_ms is null and d.fleet_observed_at is null then '{}'::jsonb
      else jsonb_build_object(
        'presence', jsonb_build_object(
          'connected', (s1.s1_online or coalesce(wl.work_online, false) or coalesce(sl.ssh_online, false)),
          'lastSeenAt', least(
            greatest(
              coalesce(wl.work_ms, -1::bigint),
              coalesce(sl.ssh_ms, -1::bigint),
              coalesce(d.fleet_observed_at, -1::bigint)
            ),
            n.now_ms
          )
        )
      )
    end
    || case
      when d.fleet_observed_at is not null and d.fleet_sources is not null
        then jsonb_build_object('sourceProtocol', 1, 'sources', d.fleet_sources)
      else '{}'::jsonb
    end
  from clock_now n
  cross join s1_live s1
  left join work_live wl on true
  left join ssh_live sl on true
$$;
revoke all on function atum_private.device_service_json(atum_private.device_services)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress,
       atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner;

notify pgrst, 'reload schema';
commit;
