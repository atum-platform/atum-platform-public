-- Project controller-advertised one-conversation support through the existing
-- authenticated enrollment/lease boundary. No new service, credential or trust
-- path is introduced; absent capability remains false.
begin;

create or replace function atum_private.cloud_enrollment_json(p_enrollment atum_private.cloud_enrollments) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_strip_nulls(jsonb_build_object('enrollmentId',p_enrollment.id,'kind',p_enrollment.kind,
    'agentPrincipal',p_enrollment.agent,'executorId',p_enrollment.executor,'deviceId',x.device,
    'state',p_enrollment.state,'trust',p_enrollment.trust,'disclosureVersion',p_enrollment.disclosure_version,
    'ownerDevice',p_enrollment.owner_device,'handoffUntil',case when p_enrollment.handoff_until is null then null else floor(extract(epoch from p_enrollment.handoff_until)*1000) end,
    'conversationReady',p_enrollment.kind='cloud' and p_enrollment.state='active' and p_enrollment.trust='trusted' and exists(
      select 1 from atum_private.matrix_executor_leases l
        join atum_private.matrix_lease_attempts t on t.executor=l.executor and t.owner=l.owner and t.agent=l.agent
      where l.owner=p_enrollment.owner and l.agent=p_enrollment.agent and l.executor=p_enrollment.executor
        and l.expires_at>statement_timestamp() and t.attempted_at>=l.acquired_at
        and t.readiness->'agentConversation'='true'::jsonb),
    'createdAt',floor(extract(epoch from p_enrollment.created_at)*1000),'updatedAt',floor(extract(epoch from p_enrollment.updated_at)*1000)))
  from atum.matrix_executors x where x.id=p_enrollment.executor;
$$;

create or replace function atum.cloud_controller_lease(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; r jsonb; access jsonb; old_token uuid; new_token uuid;
  v_generation bigint; readiness jsonb:=p_input->'readiness';
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->'protocol'<>'3'::jsonb
    or p_input->>'operation' not in ('acquire','release')
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F-]{36}$'
    or (p_input->>'operation'='acquire' and (readiness is null or jsonb_typeof(readiness)<>'object'
      or coalesce(readiness->>'runtimeRevision','') !~ '^[a-f0-9]{10,64}$'
      or jsonb_typeof(readiness->'capabilities')<>'array' or coalesce((readiness->>'definitionRevision')::integer,0)<1
      or (readiness ? 'agentConversation' and readiness->'agentConversation' is distinct from 'true'::jsonb)
      or exists(select 1 from jsonb_object_keys(readiness) k where k not in ('runtimeRevision','capabilities','definitionRevision','agentConversation'))))
    or (p_input->>'operation'='release' and coalesce(p_input->>'leaseToken','') !~ '^[0-9a-fA-F-]{36}$')
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','executorId','protocol','readiness','leaseToken'))
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller)) then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  select * into e from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' then return jsonb_build_object('held',false,'reason',coalesce(access->>'reason','entitlement_required')); end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then return jsonb_build_object('held',false,'reason','consent_required'); end if;
  if p_input->>'operation'='acquire' and not exists(select 1 from atum_private.cloud_runtime_revisions v
      where v.active and v.revision=readiness->>'runtimeRevision' and v.capabilities=readiness->'capabilities'
        and v.definition_revision=(readiness->>'definitionRevision')::integer)
  then return jsonb_build_object('held',false,'reason','upgrade_required'); end if;
  select * into x from atum.matrix_executors where id=e.executor for share;
  if x.state<>'active' or x.expires_at<=clock_timestamp() then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  select token into old_token from atum_private.matrix_executor_leases where agent=e.agent for share;
  r:=atum_private.matrix_executor_lease_selected(e.owner,jsonb_strip_nulls(jsonb_build_object('operation',p_input->>'operation','executorId',e.executor,'protocol',2,'leaseToken',p_input->>'leaseToken')),true,readiness);
  if p_input->>'operation'='release' then
    if not exists(select 1 from atum_private.matrix_executor_leases l where l.agent=e.agent and l.executor=e.executor
        and l.token=(p_input->>'leaseToken')::uuid) then
      delete from atum_private.cloud_file_lease_attestations a where a.agent=e.agent and a.executor=e.executor
        and a.lease_token=(p_input->>'leaseToken')::uuid;
    end if;
    return r;
  end if;
  if r->>'held'<>'true' then return r; end if;
  new_token:=(r->>'leaseToken')::uuid;
  insert into atum_private.cloud_file_lease_attestations(agent,executor,lease_token,runtime_revision,definition_revision,capabilities)
    values(e.agent,e.executor,new_token,readiness->>'runtimeRevision',(readiness->>'definitionRevision')::integer,readiness->'capabilities')
    on conflict(agent) do update set executor=excluded.executor,lease_token=excluded.lease_token,runtime_revision=excluded.runtime_revision,
      definition_revision=excluded.definition_revision,capabilities=excluded.capabilities,attested_at=clock_timestamp();
  return r;
end $$;

revoke all on function atum_private.cloud_enrollment_json(atum_private.cloud_enrollments)
  from public,anon,authenticated,service_role,ledger_service;
revoke all on function atum.cloud_controller_lease(uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.cloud_controller_lease(uuid,jsonb) to service_role;

commit;
