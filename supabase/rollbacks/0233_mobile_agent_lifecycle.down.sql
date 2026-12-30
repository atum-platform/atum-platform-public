-- Rollback is safe only before any phone lifecycle request exists. A request
-- may own an external MAS identity, cloud enrollment and Matrix room, so live
-- state is repaired forward rather than orphaned by schema removal.
begin;

do $$ begin
  if exists(select 1 from atum_private.mobile_agent_lifecycle_requests) then
    raise exception '0233 rollback refused: mobile agent lifecycle state exists';
  end if;
end $$;

create or replace function atum.cloud_controller_assignments(
  p_controller uuid,p_credential_digest text,p_after bigint default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
  if p_after is not null and p_after<0 then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(item order by change_id),'[]'::jsonb) into result from (
    select e.change_id,jsonb_strip_nulls(jsonb_build_object('changeId',e.change_id,
      'executorId',e.executor,'enrollmentId',e.id,'kind',e.kind,
      'ownerPrincipal',e.owner,'_ownerIssuer',coalesce(b.issuer,m.issuer),
      '_ownerMasUser',coalesce(b.subject,oi.subject),'agentPrincipal',e.agent,
      'agentUserId',m.matrix_user,'deviceId',x.device,'enrollmentState',e.state,
      'trust',e.trust,'disclosureVersion',e.disclosure_version,
      'ownerDevice',e.owner_device,
      'handoffUntil',case when e.handoff_until is null then null
        else floor(extract(epoch from e.handoff_until)*1000) end)) item
    from atum_private.cloud_enrollments e join atum.matrix_executors x on x.id=e.executor
      left join atum.matrix_agents m on m.principal=e.agent and m.owner=e.owner
      left join atum_private.cloud_owner_reader_bindings b on b.enrollment=e.id
      left join atum.principal_identities oi on oi.principal=e.owner and oi.issuer=m.issuer
    where e.controller=p_controller and (p_after is null or e.change_id>p_after)
      and (e.state<>'revoked' or e.updated_at>clock_timestamp()-interval '24 hours')
    order by e.change_id limit 100
  ) rows;
  return jsonb_build_object('assignments',result,
    'cursor','c'||coalesce((result->-1->>'changeId')::bigint,p_after,0),'pollAfterMs',5000);
end $$;

drop function atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text);
drop function atum.mobile_agent_lifecycle_snapshot(uuid,uuid);
drop function atum.mobile_agent_lifecycle_bind_enrollment(uuid,uuid,uuid);
drop function atum.mobile_agent_lifecycle_bind_agent(uuid,uuid,uuid);
drop function atum.mobile_agent_lifecycle_resume(uuid,uuid);
drop function atum.mobile_agent_lifecycle_begin(uuid,jsonb);
drop function atum.mobile_agent_lifecycle_capability(uuid);
drop table atum_private.mobile_agent_lifecycle_requests;

revoke all on function atum.cloud_controller_assignments(uuid,text,bigint)
  from public,anon,authenticated;
grant execute on function atum.cloud_controller_assignments(uuid,text,bigint) to service_role;

commit;
