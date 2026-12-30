-- File readiness is an owner-only observation.  The attestation is private and
-- is renewed only by the existing authenticated controller lease acquire path.
begin;

create table atum_private.cloud_file_lease_attestations (
  agent uuid primary key references atum.principals(id) on delete restrict,
  executor uuid not null references atum.matrix_executors(id) on delete restrict,
  lease_token uuid not null,
  runtime_revision text not null check (runtime_revision ~ '^[a-f0-9]{10,64}$'),
  definition_revision integer not null check (definition_revision > 0),
  capabilities jsonb not null check (jsonb_typeof(capabilities)='array'),
  attested_at timestamptz not null default clock_timestamp()
);
alter table atum_private.cloud_file_lease_attestations enable row level security;
revoke all on atum_private.cloud_file_lease_attestations from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- This is the frozen protocol-3 lease implementation with its result shape and
-- all admission checks retained.  The sole additive effect records the exact
-- runtime evidence after a successful acquire, and removes it after a release
-- that actually withdrew that exact term.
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
      or exists(select 1 from jsonb_object_keys(readiness) k where k not in ('runtimeRevision','capabilities','definitionRevision'))))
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
  r:=atum.matrix_executor_lease(e.owner,jsonb_strip_nulls(jsonb_build_object('operation',p_input->>'operation','executorId',e.executor,'protocol',2,'leaseToken',p_input->>'leaseToken')));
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
  if old_token is distinct from new_token then
    insert into atum_private.cloud_lease_generations(agent,generation) values(e.agent,1)
      on conflict(agent) do update set generation=atum_private.cloud_lease_generations.generation+1
      returning atum_private.cloud_lease_generations.generation into v_generation;
  else
    select g.generation into v_generation from atum_private.cloud_lease_generations g where g.agent=e.agent;
  end if;
  return r || jsonb_build_object('selection',jsonb_build_object('generation',coalesce(v_generation,1),
    'reason',case when old_token is null then 'only_eligible' else 'holder_retained' end,'yield',false));
end $$;

create function atum.cloud_file_status(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare agents jsonb;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('agentPrincipal',m.principal,'available',
    exists(select 1
      from atum_private.cloud_enrollments e
      join atum.matrix_executors x on x.id=e.executor and x.state='active' and x.expires_at>clock_timestamp()
      join atum_private.matrix_executor_leases l on l.agent=e.agent and l.executor=e.executor and l.expires_at>clock_timestamp()
      join atum_private.cloud_file_lease_attestations t on t.agent=e.agent and t.executor=e.executor and t.lease_token=l.token
      join atum_private.cloud_runtime_revisions v on v.active and v.revision=t.runtime_revision
        and v.definition_revision=t.definition_revision and v.capabilities=t.capabilities
      where e.owner=p_owner and e.agent=m.principal and e.kind='cloud' and e.state='active' and e.trust='trusted'
        and t.capabilities @> '["files"]'::jsonb
        and exists(select 1 from atum_private.drive_mappings d where d.principal=p_owner and d.state='active')
        and (atum.cloud_entitlement(p_owner)->>'effective')<>'none'
        and atum_private.cloud_consent_current(p_owner,e.kind,e.disclosure_version)
    )) order by m.principal),'[]'::jsonb) into agents
  from atum.matrix_agents m
    join atum.principals p on p.id=m.principal and p.kind='agent' and p.state='active'
    join atum.assistants a on a.principal=m.principal and a.owner_principal=m.owner and a.status='active'
  where m.owner=p_owner and m.app_id is null;
  return jsonb_build_object('agents',agents);
end $$;

revoke all on function atum.cloud_file_status(uuid) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_file_status(uuid) to service_role;

commit;
