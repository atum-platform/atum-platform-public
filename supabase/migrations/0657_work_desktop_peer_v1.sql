-- atum.work-desktop-peer/1. Private, short-lived advertisements for the owner's other Macs.
begin;
set local lock_timeout = '5s';

create table atum_private.work_desktop_peer_hosts (
  device_service_id uuid primary key references atum_private.device_services(device_service_id) on delete cascade,
  owner_principal uuid not null,
  enrollment_epoch integer not null check (enrollment_epoch >= 0),
  route_epoch integer not null check (route_epoch between 1 and 999999999),
  environment_id uuid not null,
  endpoint text not null check (
    octet_length(endpoint) <= 261 and endpoint collate "C" ~
      '^https://([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+(atumplatform|trycloudflare)\.com$'
  ),
  expires_at timestamptz not null,
  updated_at timestamptz not null default now()
);
create index work_desktop_peer_hosts_owner on atum_private.work_desktop_peer_hosts(owner_principal);
alter table atum_private.work_desktop_peer_hosts enable row level security;
revoke all on table atum_private.work_desktop_peer_hosts from public, anon, authenticated;
grant select, insert, update, delete on table atum_private.work_desktop_peer_hosts to service_role;

create function atum_private.work_desktop_peer_device_cleanup() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.state <> 'active' or new.enrollment_epoch is distinct from old.enrollment_epoch then
    delete from atum_private.work_desktop_peer_hosts where device_service_id = new.device_service_id;
  end if;
  return null;
end $$;
revoke all on function atum_private.work_desktop_peer_device_cleanup() from public, anon, authenticated, service_role;
create trigger work_desktop_peer_device_cleanup
  after update of state, enrollment_epoch on atum_private.device_services
  for each row execute function atum_private.work_desktop_peer_device_cleanup();

-- A single owner-scoped RPC keeps enrollment validation and writes in one transaction.
-- Reads and mint preflight share one snapshot of the target, policy, liveness and host.
create function atum.work_desktop_peer(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  caller atum_private.device_services;
  op text := p_input->>'operation';
  target_id uuid;
  expiry_ms bigint;
  now_ms bigint;
  peers jsonb;
begin
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then return '{"error":"caller_denied"}'; end if;
  select * into caller from atum_private.device_services
    where device_service_id = (p_input->>'deviceServiceId')::uuid and owner_principal = p_owner
      and state = 'active' and platform = 'macos'
    for update;
  if not found then return '{"error":"caller_denied"}'; end if;

  if op = 'work_desktop_peer_host_clear' then
    delete from atum_private.work_desktop_peer_hosts
      where device_service_id = caller.device_service_id and owner_principal = caller.owner_principal;
    return jsonb_build_object('ok', true, 'cleared', found);
  elsif op = 'work_desktop_peer_host_set' then
    expiry_ms := (p_input->>'expiresAtMs')::bigint;
    now_ms := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
    if expiry_ms is null or expiry_ms <= now_ms or expiry_ms > now_ms + 3600000 then
      return '{"error":"invalid"}';
    end if;
    if exists (select 1 from atum_private.work_phone_company_hosts where device_service_id = caller.device_service_id) then
      return '{"error":"company_host_restricted"}';
    end if;
    insert into atum_private.work_desktop_peer_hosts (
      device_service_id, owner_principal, enrollment_epoch, route_epoch, environment_id, endpoint, expires_at
    ) values (
      caller.device_service_id, caller.owner_principal, caller.enrollment_epoch, (p_input->>'routeEpoch')::integer,
      (p_input->>'environmentId')::uuid, p_input->>'endpoint', to_timestamp(expiry_ms / 1000.0)
    ) on conflict (device_service_id) do update set
      owner_principal = excluded.owner_principal, enrollment_epoch = excluded.enrollment_epoch,
      route_epoch = excluded.route_epoch, environment_id = excluded.environment_id,
      endpoint = excluded.endpoint, expires_at = excluded.expires_at, updated_at = clock_timestamp();
    return jsonb_build_object('ok', true, 'deviceServiceId', caller.device_service_id,
      'enrollmentEpoch', caller.enrollment_epoch, 'routeEpoch', p_input->'routeEpoch',
      'environmentId', p_input->'environmentId', 'endpoint', p_input->'endpoint', 'expiresAtMs', expiry_ms);
  elsif op = 'work_desktop_peer_assertion_mint' then
    target_id := (p_input->>'targetDeviceServiceId')::uuid;
    if target_id is null then return '{"error":"invalid"}'; end if;
    if target_id = caller.device_service_id then return '{"error":"target_same_device"}'; end if;
  elsif op is distinct from 'work_desktop_peers_read' then
    return '{"error":"invalid"}';
  end if;

  -- Same three-state projection as 0641. The 0606 view owns heartbeat aging,
  -- rotation and route fences, and the legacy connected-fact fallback.
  select coalesce(jsonb_agg(jsonb_build_object(
    'deviceServiceId', d.device_service_id, 'displayName', d.display_name, 'enrollmentEpoch', d.enrollment_epoch,
    'livenessState', case when lv.liveness in ('online', 'degraded') then 'online'
                          when lv.liveness = 'sleeping' then 'sleeping' else 'offline' end,
    'lastSeenAt', atum_private.work_phone_iso_utc(to_timestamp(lv.last_heartbeat_at_ms / 1000.0)),
    'companyRestricted', ch.device_service_id is not null,
    'host', case when h.device_service_id is not null then jsonb_build_object(
      'enrollmentEpoch', h.enrollment_epoch, 'endpoint', h.endpoint, 'environmentId', h.environment_id,
      'routeEpoch', h.route_epoch, 'expiresAtMs', floor(extract(epoch from h.expires_at) * 1000)::bigint
    ) end
  ) order by d.device_service_id), '[]'::jsonb) into peers
  from atum_private.device_services d
  left join atum_private.work_device_liveness_view(caller.owner_principal) lv on lv.device_service_id = d.device_service_id
  left join atum_private.work_phone_company_hosts ch on ch.device_service_id = d.device_service_id
  left join atum_private.work_desktop_peer_hosts h on h.device_service_id = d.device_service_id
    and h.owner_principal = d.owner_principal and h.enrollment_epoch = d.enrollment_epoch
    and h.expires_at > clock_timestamp() and ch.device_service_id is null
  where d.owner_principal = caller.owner_principal and d.state = 'active' and d.platform = 'macos'
    and d.device_service_id <> caller.device_service_id and (target_id is null or d.device_service_id = target_id);

  return jsonb_build_object('ownerPrincipal', caller.owner_principal, 'callerId', caller.device_service_id,
    'callerEpoch', caller.enrollment_epoch, 'peers', peers);
end $$;
revoke all on function atum.work_desktop_peer(uuid, jsonb) from public, anon, authenticated;
grant execute on function atum.work_desktop_peer(uuid, jsonb) to service_role;
commit;
