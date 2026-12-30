-- atum.work-mobile-sync/1. Owner-scoped Mac host directory and target preflight for mobile T3 sync.
begin;
set local lock_timeout = '5s';

create function atum.work_mobile_sync_hosts(p_owner uuid, p_target uuid default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  hosts jsonb;
begin
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    return '{"error":"caller_denied"}'::jsonb;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'deviceServiceId', d.device_service_id,
    'displayName', d.display_name,
    'enrollmentEpoch', d.enrollment_epoch,
    'livenessState', case
      when lv.liveness in ('online', 'degraded') then 'online'
      when lv.liveness = 'sleeping' then 'sleeping'
      else 'offline'
    end,
    'lastSeenAt', atum_private.work_phone_iso_utc(to_timestamp(lv.last_heartbeat_at_ms / 1000.0)),
    'companyRestricted', ch.device_service_id is not null,
    'host', case
      when h.device_service_id is not null then jsonb_build_object(
        'enrollmentEpoch', h.enrollment_epoch,
        'endpoint', h.endpoint,
        'environmentId', h.environment_id,
        'routeEpoch', h.route_epoch,
        'expiresAtMs', floor(extract(epoch from h.expires_at) * 1000)::bigint
      )
    end
  ) order by d.device_service_id), '[]'::jsonb) into hosts
  from atum_private.device_services d
  left join atum_private.work_device_liveness_view(p_owner) lv
    on lv.device_service_id = d.device_service_id
  left join atum_private.work_phone_company_hosts ch
    on ch.device_service_id = d.device_service_id
  left join atum_private.work_desktop_peer_hosts h
    on h.device_service_id = d.device_service_id
   and h.owner_principal = d.owner_principal
   and h.enrollment_epoch = d.enrollment_epoch
   and h.expires_at > clock_timestamp()
   and ch.device_service_id is null
  where d.owner_principal = p_owner
    and d.state = 'active'
    and d.platform = 'macos'
    and (p_target is null or d.device_service_id = p_target);

  return jsonb_build_object('ownerPrincipal', p_owner, 'hosts', coalesce(hosts, '[]'::jsonb));
end $$;

revoke all on function atum.work_mobile_sync_hosts(uuid, uuid) from public, anon, authenticated;
grant execute on function atum.work_mobile_sync_hosts(uuid, uuid) to service_role;
commit;
