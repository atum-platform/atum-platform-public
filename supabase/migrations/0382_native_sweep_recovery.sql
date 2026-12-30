begin;
-- N6 is not activated yet. Never silently leave an older live admission unrecoverable.
do $$ begin
  if exists(select 1 from atum_private.agent_job_arms a join atum_private.cloud_occurrences o
    on o.id=a.occurrence where a.state='fired' and a.job_id like 'as\_%' escape '\'
      and o.state in ('claimed','dispatched')) then
    raise exception '0382 requires draining pre-migration native sweep admissions';
  end if;
end $$;
-- Preserve the exact admission result, never replay a different request hash.
alter table atum_private.agent_job_arms add column sweep_admission jsonb,
  add column sweep_home_id uuid, add column sweep_home_epoch bigint;
create function atum_private.agent_sweep_recovery_record(p_executor uuid,p_input jsonb,p_result jsonb)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_input->>'operation'='claim' and p_result->>'decision'='claimed' then
    update atum_private.agent_job_arms a set sweep_admission=p_result,
      sweep_home_id=h.home_id,sweep_home_epoch=h.home_epoch
    from atum_private.cloud_enrollments e
    left join atum_private.agent_home_placements h on h.agent_principal=e.agent and h.owner_principal=e.owner
    where e.executor=p_executor and a.agent=e.agent and a.id=(p_input->>'requestId')::uuid
      and a.occurrence=(p_result->>'occurrenceId')::uuid and a.sweep_admission is null;
  end if;
end $$;
alter function atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb) rename to cloud_controller_agent_sweep_pre_0382;
create function atum.cloud_controller_agent_sweep(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
  if p_input->>'operation'='recover' then return atum_private.agent_sweep_recover(p_controller,p_credential_digest,p_executor,p_input); end if;
  result:=atum.cloud_controller_agent_sweep_pre_0382(p_controller,p_credential_digest,p_executor,p_input);
  perform atum_private.agent_sweep_recovery_record(p_executor,p_input,result);
  return result;
end $$;
revoke all on function atum.cloud_controller_agent_sweep_pre_0382(uuid,text,uuid,jsonb),atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb) to service_role;
alter function atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint) rename to cloud_controller_agent_sweep_v2_pre_0382;
create function atum.cloud_controller_agent_sweep_v2(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb,p_admitted_sources jsonb,p_gate_revision bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
  result:=atum.cloud_controller_agent_sweep_v2_pre_0382(p_controller,p_credential_digest,p_executor,p_input,p_admitted_sources,p_gate_revision);
  perform atum_private.agent_sweep_recovery_record(p_executor,p_input,result);
  return result;
end $$;
revoke all on function atum.cloud_controller_agent_sweep_v2_pre_0382(uuid,text,uuid,jsonb,jsonb,bigint),atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint) to service_role;
create function atum_private.agent_sweep_recover(p_controller uuid,p_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; l atum_private.matrix_executor_leases;
  h atum_private.agent_home_placements; arm atum_private.agent_job_arms;
  o atum_private.cloud_occurrences; d atum_private.agent_job_definitions;
  result jsonb; expiry timestamptz;
begin
  if not atum_private.json_keys_exact(p_input,array['profile','operation','armId','leaseToken'])
    or p_input->>'profile' is distinct from 'atum.agent-sweep-recovery/1'
    or p_input->>'operation' is distinct from 'recover'
    or not atum_private.json_uuid(p_input->'leaseToken')
    or (p_input->'armId'<>'null'::jsonb and not atum_private.json_uuid(p_input->'armId')) then
    raise exception 'matrix_invalid' using detail='invalid'; end if;
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_digest);
  if not atum_private.cloud_owner_serial(a.owner_principal) then raise exception 'matrix_denied'; end if;
  select * into l from atum_private.matrix_executor_leases where agent=a.principal and executor=p_executor
    and token=(p_input->>'leaseToken')::uuid and expires_at>clock_timestamp() for share;
  if not found then raise exception 'matrix_denied' using detail='stale_lease'; end if;
  select * into h from atum_private.agent_home_placements where agent_principal=a.principal
    and owner_principal=a.owner_principal for share;
  if h.home_id is not null and (h.state<>'active' or h.location_kind<>'cloud' or h.active_move_id is not null) then
    raise exception 'matrix_denied' using detail='home_unavailable'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||a.principal::text,316));
  select ar.* into arm from atum_private.agent_job_arms ar
    join atum_private.cloud_occurrences c on c.id=ar.occurrence and c.agent=ar.agent
    where ar.agent=a.principal and ar.owner=a.owner_principal and ar.sweep_admission is not null
      and ((p_input->'armId'='null'::jsonb and c.state in ('claimed','dispatched')) or ar.id=(p_input->>'armId')::uuid)
    order by ar.created_at desc limit 1 for update of ar;
  result:=jsonb_build_object('profile','atum.agent-sweep-recovery/1','agentPrincipal',a.principal,'recovery',null);
  if not found then
    if p_input->'armId'<>'null'::jsonb and not exists(select 1 from atum_private.agent_job_arms
      where id=(p_input->>'armId')::uuid and agent=a.principal and job_id='as_'||replace(a.principal::text,'-',''))
      then raise exception 'matrix_not_found'; end if;
    return result;
  end if;
  if arm.sweep_home_id is distinct from h.home_id or arm.sweep_home_epoch is distinct from h.home_epoch then
    raise exception 'matrix_denied' using detail='stale_home_epoch'; end if;
  select * into o from atum_private.cloud_occurrences where id=arm.occurrence and agent=a.principal for update;
  -- Dispatch is irreversible here. Never requeue/re-authorize dispatched or terminal work.
  if o.state='claimed' then
    expiry:=least(l.expires_at,(select expires_at from atum.matrix_executors where id=p_executor));
    update atum_private.cloud_occurrences set executor=p_executor,lease_token=l.token,expires_at=expiry,
      sweep_authority=jsonb_build_object('kind','cloud','executorId',p_executor,'leaseGeneration',
        (select generation from atum_private.cloud_lease_generations where agent=a.principal))
      where id=o.id;
    update atum_private.cloud_agent_queue set state='queued',taken_lease_generation=null,
      taken_lease_token_hash=null,taken_at=null where agent_principal=a.principal and occurrence_id=o.id
      and state='taken' and not dispatched and taken_lease_token_hash is distinct from atum_private.lease_token_hash(l.token::text);
  end if;
  select * into d from atum_private.agent_job_definitions where job_id=arm.job_id
    and definition_revision=arm.definition_revision and definition_digest=arm.definition_digest;
  return result||jsonb_build_object('recovery',jsonb_build_object('admission',arm.sweep_admission,
    'dispatchState',o.state,'expiresAt',floor(extract(epoch from coalesce(expiry,o.expires_at))*1000)::bigint,'fire',atum_private.agent_job_definition_json(d)||jsonb_build_object('arm',atum_private.agent_job_arm_json(arm))));
end $$;
revoke all on function atum_private.agent_sweep_recover(uuid,text,uuid,jsonb),
  atum_private.agent_sweep_recovery_record(uuid,jsonb,jsonb) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
commit;
