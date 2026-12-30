-- Prefer a durable active cloud enrollment over newer revoked history. A
-- revoked-only history is absence, so a live local executor can be reported.
-- Apply only after 0215_cloud_admission_busy.sql.
begin;

create or replace function atum.cloud_execution_status(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare agents jsonb;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('agentPrincipal',m.principal,
    'readiness',case
      when ce.id is not null and ce.trust='recovery_needed' then 'recovery_needed'
      when ce.id is not null and ce.state in ('provisioning','awaiting_trust') then 'starting'
      when ce.id is not null and ce.state='active' and ce.trust='trusted' and cx.state='active' and cx.expires_at>clock_timestamp()
        then case when cl.agent is not null and cl.expires_at>clock_timestamp() then 'busy' else 'ready' end
      when ce.id is null and lx.id is not null and lx.state='active' and lx.expires_at>clock_timestamp()
        then case when ll.agent is not null and ll.expires_at>clock_timestamp() then 'busy' else 'ready' end
      else 'offline' end,
    'executor',case when ce.id is not null then 'cloud' when lx.id is not null and lx.state='active' and lx.expires_at>clock_timestamp() then 'local' else null end,
    'enrollment',case when ce.id is null then null else jsonb_build_object('enrollmentId',ce.id,'state',ce.state,'trust',ce.trust) end)
    order by m.principal),'[]'::jsonb) into agents
  from atum.matrix_agents m join atum.principals p on p.id=m.principal and p.state='active'
    join atum.assistants a on a.principal=m.principal and a.owner_principal=m.owner and a.status='active'
    left join lateral (select * from atum_private.cloud_enrollments e where e.owner=m.owner and e.agent=m.principal and e.kind='cloud'
      and e.state<>'revoked' order by (e.state='active') desc,e.created_at desc,e.id desc limit 1) ce on true
    left join atum.matrix_executors cx on cx.id=ce.executor
    left join atum_private.matrix_executor_leases cl on cl.agent=m.principal and cl.executor=ce.executor
    left join lateral (select x.* from atum.matrix_executors x where x.owner=m.owner and x.agent=m.principal and x.kind='local'
      order by x.updated_at desc limit 1) lx on true
    left join atum_private.matrix_executor_leases ll on ll.agent=m.principal and ll.executor=lx.id
  where m.owner=p_owner and m.app_id is null;
  return jsonb_build_object('agents',agents,'scheduling',jsonb_build_object('available',false,'reason','not_yet_supported'));
end $$;

revoke all on function atum.cloud_execution_status(uuid) from public,anon,authenticated;
grant execute on function atum.cloud_execution_status(uuid) to service_role;

commit;
