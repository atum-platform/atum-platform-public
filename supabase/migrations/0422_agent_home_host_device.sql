-- 0422: Resolve owner-bound Mac services by host device, retaining agent-device compatibility.
-- Host wins when both map; the active owner/device unique index and LIMIT 1 prevent fanout.

CREATE OR REPLACE FUNCTION atum_private.agent_home_current_executor(p_owner uuid, p_agent uuid)
 RETURNS TABLE(executor uuid, device text, device_service uuid, location_kind text, lease_id uuid, lease_expires timestamp with time zone, executor_term bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  select l.executor,x.device,d.device_service_id,case when x.kind='cloud' then 'cloud' else 'mac' end,
    l.token,l.expires_at,coalesce(g.generation,1)
  from atum_private.matrix_executor_leases l
  join atum.matrix_executors x on x.id=l.executor and x.owner=l.owner and x.agent=l.agent
  left join atum_private.cloud_lease_generations g on g.agent=l.agent
  left join lateral (
      select service.device_service_id from atum_private.device_services service
      where service.owner_principal=l.owner and service.state='active'
        and service.matrix_device_id in (x.host_device,x.device)
      order by (service.matrix_device_id=x.host_device) desc nulls last
      limit 1
    ) d on true
  where l.owner=p_owner and l.agent=p_agent and l.expires_at>clock_timestamp()
    and x.state in ('active','rotating') and x.expires_at>clock_timestamp()
    and (x.kind='cloud' or d.device_service_id is not null)
$function$;

CREATE OR REPLACE FUNCTION atum_private.agent_home_current_reachability(p atum_private.agent_home_placements)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare r atum_private.agent_home_readiness; m atum_private.agent_home_moves; v_last bigint;
  v_move_silence boolean:=false; v_fresh boolean:=false;
begin
  if p.active_move_id is not null then
    select * into m from atum_private.agent_home_moves where move_id=p.active_move_id;
    v_move_silence:=found and m.source_kind=p.location_kind
      and m.source_device_service_id is not distinct from p.location_device_service_id
      and m.status in ('draining','ready_to_commit');
  end if;
  select * into r from atum_private.agent_home_readiness x where x.home_id=p.home_id
    and x.home_epoch=p.home_epoch and x.location_kind=p.location_kind
    and x.location_device_service_id is not distinct from p.location_device_service_id
    order by x.received_at_platform desc limit 1;
  if found then
    v_last:=floor(extract(epoch from r.received_at_platform)*1000)::bigint;
    v_fresh:=r.received_at_platform>clock_timestamp()-interval '2 minutes' or v_move_silence;
    if v_fresh then
      if r.reachable and r.home_accessible and r.runtime_usable and r.matrix_intake_working then
        return jsonb_build_object('state','reachable','lastSeenAtPlatform',v_last);
      end if;
      if r.power_state in ('asleep_wakeable','asleep_not_wakeable') then
        return jsonb_build_object('state','asleep','lastSeenAtPlatform',v_last);
      end if;
      return jsonb_build_object('state','offline','lastSeenAtPlatform',v_last);
    end if;
  end if;
  select floor(extract(epoch from greatest(l.acquired_at,x.updated_at))*1000)::bigint into v_last
    from atum_private.matrix_executor_leases l
    join atum.matrix_executors x on x.id=l.executor and x.owner=l.owner and x.agent=l.agent
    left join lateral (
      select service.device_service_id from atum_private.device_services service
      where service.owner_principal=l.owner and service.state='active'
        and service.matrix_device_id in (x.host_device,x.device)
      order by (service.matrix_device_id=x.host_device) desc nulls last
      limit 1
    ) d on true
    where l.owner=p.owner_principal and l.agent=p.agent_principal and l.expires_at>clock_timestamp()
      and case when x.kind='cloud' then 'cloud' else 'mac' end=p.location_kind
      and (case when x.kind='cloud' then null else d.device_service_id end) is not distinct from p.location_device_service_id
    limit 1;
  if found then return jsonb_build_object('state','reachable','lastSeenAtPlatform',v_last); end if;
  return jsonb_build_object('state','offline','lastSeenAtPlatform',v_last);
end $function$;
