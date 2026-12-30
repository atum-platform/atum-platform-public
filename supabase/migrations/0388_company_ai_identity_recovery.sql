-- Company AI identity recovery: an operator-only, exact-request repair for a
-- provider session that is already proven revoked. Provider evidence is read by
-- the Shell operator adapter; this RPC accepts no caller-supplied provider flag.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.company_ai_agents') is null
    or to_regclass('atum_private.company_ai_session_operations') is null
    or to_regclass('atum_private.company_ai_leases') is null
    or to_regclass('atum_private.cloud_lease_generations') is null
    or to_regprocedure('atum.company_ai_configure(uuid,uuid,jsonb)') is null
  then
    raise exception '0388 refused: apply Company AI identity predecessors first';
  end if;
  if to_regprocedure('atum.company_ai_identity_recovery_plan(text,uuid,uuid,uuid,uuid,text)') is not null
    or to_regprocedure('atum.company_ai_identity_recover(text,uuid,uuid,uuid,uuid,text)') is not null
    or exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='company_ai_session_operations' and column_name='recovery_request')
  then
    raise exception '0388 refused: already applied or partial 0388 state';
  end if;
end
$guard$;

-- The terminal revoked operation is also the durable recovery receipt. This
-- keeps the repair attached to the provider outcome it resolves instead of
-- creating a second identity or a parallel replay ledger.
alter table atum_private.company_ai_session_operations
  add column recovery_request uuid unique,
  add column recovery_operator text
    check(recovery_operator is null or recovery_operator ~ '^[A-Za-z0-9._@:+-]{1,128}$'),
  add column recovery_reason text
    check(recovery_reason is null or length(recovery_reason) between 1 and 500),
  add column recovery_result jsonb,
  add column recovered_at timestamptz,
  add constraint company_ai_session_recovery_receipt_check check(
    (recovery_request is null and recovery_operator is null and recovery_reason is null
      and recovery_result is null and recovered_at is null)
    or (recovery_request is not null and recovery_operator is not null and recovery_reason is not null
      and recovery_result is not null and recovered_at is not null and state='revoked'));

-- Read-only preflight. It returns the exact private provider binding only to the
-- operator adapter, which then reads MAS directly. Wrong state is visible in a
-- dry run but never becomes an effect authorization.
create function atum.company_ai_identity_recovery_plan(
  p_operator text,p_request uuid,p_company uuid,p_agent uuid,p_executor uuid,p_reason text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  a atum_private.company_ai_agents;
  x atum.matrix_executors;
  e atum_private.cloud_enrollments;
  m atum.matrix_agents;
  j atum_private.company_ai_identity_jobs;
  op atum_private.company_ai_session_operations;
  receipt atum_private.company_ai_session_operations;
  lease_state text;
  unresolved boolean;
  generation_value bigint;
  custody_rows bigint;
  home_id uuid;
  home_epoch bigint;
  eligible boolean;
begin
  if p_operator is null or p_operator !~ '^[A-Za-z0-9._@:+-]{1,128}$'
    or p_operator like 'migration:%' or p_request is null or p_company is null or p_agent is null
    or p_executor is null or p_reason is null or length(p_reason) not between 1 and 500 then
    raise exception 'company_ai_recovery_invalid' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('company-ai-recovery-request:'||p_request::text,388));
  select * into receipt from atum_private.company_ai_session_operations where recovery_request=p_request;
  if found then
    select * into a from atum_private.company_ai_agents where executor=receipt.executor;
    if a.company is null or (a.company,a.agent,a.executor,receipt.recovery_operator,receipt.recovery_reason)
      is distinct from (p_company,p_agent,p_executor,p_operator,p_reason) then
      raise exception 'company_ai_recovery_request_conflict' using errcode='PT409';
    end if;
    select * into x from atum.matrix_executors where id=a.executor;
    select * into e from atum_private.cloud_enrollments where executor=a.executor and kind='company_ai';
    select case when l.executor is null then 'absent'
        when l.expires_at>clock_timestamp() then 'live' else 'expired' end
      into lease_state from (select 1) seed left join atum_private.company_ai_leases l on l.executor=a.executor;
    select exists(select 1 from atum_private.company_ai_session_operations
      where executor=a.executor and state in ('pending','uncertain')) into unresolved;
    return jsonb_build_object('schemaVersion',1,'state','replayed','companyId',p_company,
      'agentPrincipal',p_agent,'executorId',p_executor,'assignmentEpoch',a.assignment_epoch,
      'leaseGeneration',(select generation from atum_private.cloud_lease_generations where agent=a.agent),
      'preconditions',jsonb_build_object('agentState',a.state,'executorState',x.state,
        'enrollmentState',e.state,'trustState',e.trust,'leaseState',lease_state,
        'unresolvedSessionOperation',unresolved,'revokedOperation',true,'bindingExact',true),
      'retained',jsonb_build_object('home',true,'custody',true,'identity',true),
      'result',jsonb_set(receipt.recovery_result,'{replayed}','true'::jsonb),
      '_issuer',null,'_masUser',null,'_matrixUser',null,'_sessionId',null);
  end if;

  perform pg_advisory_xact_lock(hashtextextended('company-ai:'||p_company::text,321));
  select * into a from atum_private.company_ai_agents where company=p_company;
  if not found or (a.agent,a.executor) is distinct from (p_agent,p_executor) then
    raise exception 'company_ai_recovery_binding_mismatch' using errcode='PT403';
  end if;
  select * into x from atum.matrix_executors where id=p_executor and owner=p_company and agent=p_agent and kind='company_ai';
  select * into e from atum_private.cloud_enrollments where executor=p_executor and owner=p_company
    and agent=p_agent and kind='company_ai';
  select * into m from atum.matrix_agents where owner=p_company and principal=p_agent;
  select * into j from atum_private.company_ai_identity_jobs where company=p_company
    and agent=p_agent and executor=p_executor and state='bound';
  if x.id is null or e.id is null or m.principal is null or j.company is null then
    raise exception 'company_ai_recovery_binding_mismatch' using errcode='PT403';
  end if;
  select * into op from atum_private.company_ai_session_operations
    where executor=p_executor and state='revoked' and session_id=x.session_id
    order by updated_at desc limit 1;
  select case when l.executor is null then 'absent'
      when l.expires_at>clock_timestamp() then 'live' else 'expired' end
    into lease_state from (select 1) seed left join atum_private.company_ai_leases l on l.executor=p_executor;
  select exists(select 1 from atum_private.company_ai_session_operations
    where executor=p_executor and state in ('pending','uncertain')) into unresolved;
  select generation into generation_value from atum_private.cloud_lease_generations where agent=p_agent;
  select h.home_id,h.home_epoch into home_id,home_epoch from atum_private.agent_home_placements h
    where h.owner_principal=p_company and h.agent_principal=p_agent and h.state='active';
  select count(*) into custody_rows from atum_private.company_ai_custody where executor=p_executor;
  eligible:=a.state='attention' and x.state='revoked' and x.session_id is not null
    and e.state='revoked' and e.trust='recovery_needed' and lease_state<>'live'
    and not unresolved and op.operation is not null and generation_value is not null
    and home_id is not null and custody_rows>0;
  return jsonb_build_object('schemaVersion',1,'state',case when eligible then 'eligible' else 'refused' end,
    'companyId',p_company,'agentPrincipal',p_agent,'executorId',p_executor,
    'assignmentEpoch',a.assignment_epoch,'leaseGeneration',generation_value,
    'preconditions',jsonb_build_object('agentState',a.state,'executorState',x.state,
      'enrollmentState',e.state,'trustState',e.trust,'leaseState',lease_state,
      'unresolvedSessionOperation',unresolved,'revokedOperation',op.operation is not null,
      'bindingExact',true),
    'retained',jsonb_build_object('home',home_id is not null,'homeEpoch',home_epoch,
      'custodyRows',custody_rows,'identity',true),'result',null,
    '_issuer',case when eligible then m.issuer else null end,
    '_masUser',case when eligible then m.mas_user else null end,
    '_matrixUser',case when eligible then m.matrix_user else null end,
    '_sessionId',case when eligible then x.session_id else null end);
end $$;

create function atum.company_ai_identity_recover(
  p_operator text,p_request uuid,p_company uuid,p_agent uuid,p_executor uuid,p_reason text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  a atum_private.company_ai_agents;
  x atum.matrix_executors;
  e atum_private.cloud_enrollments;
  m atum.matrix_agents;
  j atum_private.company_ai_identity_jobs;
  op atum_private.company_ai_session_operations;
  receipt atum_private.company_ai_session_operations;
  lease_row atum_private.company_ai_leases;
  generation_value bigint;
  result_value jsonb;
  custody_rows bigint;
  home_id uuid;
  home_epoch bigint;
begin
  if p_operator is null or p_operator !~ '^[A-Za-z0-9._@:+-]{1,128}$'
    or p_operator like 'migration:%' or p_request is null or p_company is null or p_agent is null
    or p_executor is null or p_reason is null or length(p_reason) not between 1 and 500 then
    raise exception 'company_ai_recovery_invalid' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('company-ai-recovery-request:'||p_request::text,388));
  select * into receipt from atum_private.company_ai_session_operations where recovery_request=p_request for update;
  if found then
    select * into a from atum_private.company_ai_agents where executor=receipt.executor;
    if a.company is null or (a.company,a.agent,a.executor,receipt.recovery_operator,receipt.recovery_reason)
      is distinct from (p_company,p_agent,p_executor,p_operator,p_reason) then
      raise exception 'company_ai_recovery_request_conflict' using errcode='PT409';
    end if;
    return jsonb_set(receipt.recovery_result,'{replayed}','true'::jsonb);
  end if;

  perform pg_advisory_xact_lock(hashtextextended('company-ai:'||p_company::text,321));
  select * into a from atum_private.company_ai_agents where company=p_company for update;
  if not found or (a.agent,a.executor) is distinct from (p_agent,p_executor) then
    raise exception 'company_ai_recovery_binding_mismatch' using errcode='PT403';
  end if;
  select * into x from atum.matrix_executors where id=p_executor and owner=p_company and agent=p_agent
    and kind='company_ai' for update;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and owner=p_company
    and agent=p_agent and kind='company_ai' for update;
  select * into m from atum.matrix_agents where owner=p_company and principal=p_agent for share;
  select * into j from atum_private.company_ai_identity_jobs where company=p_company
    and agent=p_agent and executor=p_executor and state='bound' for share;
  if x.id is null or e.id is null or m.principal is null or j.company is null then
    raise exception 'company_ai_recovery_binding_mismatch' using errcode='PT403';
  end if;
  if a.state<>'attention' or x.state<>'revoked' or x.session_id is null
    or e.state<>'revoked' or e.trust<>'recovery_needed' then
    raise exception 'company_ai_recovery_wrong_state' using errcode='PT409';
  end if;
  select * into lease_row from atum_private.company_ai_leases where executor=p_executor for update;
  if found and lease_row.expires_at>clock_timestamp() then
    raise exception 'company_ai_recovery_live_lease' using errcode='PT409';
  end if;
  if exists(select 1 from atum_private.company_ai_session_operations
      where executor=p_executor and state in ('pending','uncertain')) then
    raise exception 'company_ai_recovery_session_unresolved' using errcode='PT409';
  end if;
  select * into op from atum_private.company_ai_session_operations
    where executor=p_executor and state='revoked' and session_id=x.session_id
    order by updated_at desc limit 1 for update;
  if not found then raise exception 'company_ai_recovery_revocation_missing' using errcode='PT409'; end if;
  select h.home_id,h.home_epoch into home_id,home_epoch from atum_private.agent_home_placements h
    where h.owner_principal=p_company and h.agent_principal=p_agent and h.state='active' for share;
  select count(*) into custody_rows from atum_private.company_ai_custody where executor=p_executor;
  if home_id is null or custody_rows<1 then
    raise exception 'company_ai_recovery_lineage_missing' using errcode='PT409';
  end if;
  update atum_private.cloud_lease_generations set generation=generation+1,selection_reason='only_eligible'
    where agent=p_agent and generation<9007199254740991 returning generation into generation_value;
  if generation_value is null or a.assignment_epoch>=9007199254740991 then
    raise exception 'company_ai_recovery_generation_exhausted' using errcode='PT409';
  end if;
  delete from atum_private.company_ai_leases where executor=p_executor;
  update atum_private.company_ai_agents set assignment_epoch=assignment_epoch+1,state='preparing'
    where company=p_company returning * into a;
  update atum.matrix_executors set state='creating',session_id=null,expires_at=null,updated_at=clock_timestamp()
    where id=p_executor;
  update atum_private.cloud_enrollments set state='provisioning',trust='pending' where executor=p_executor;
  update atum_private.company_ai_channel_memberships membership set assignment_epoch=a.assignment_epoch,
    updated_at=clock_timestamp() where membership.company=p_company and membership.agent=p_agent;
  result_value:=jsonb_build_object('schemaVersion',1,'companyId',p_company,'agentPrincipal',p_agent,
    'executorId',p_executor,'assignmentEpoch',a.assignment_epoch,'leaseGeneration',generation_value,
    'state','preparing','retainedIdentity',true,'retainedHome',true,'retainedCustodyRows',custody_rows,
    'replayed',false);
  update atum_private.company_ai_session_operations set recovery_request=p_request,
    recovery_operator=p_operator,recovery_reason=p_reason,recovery_result=result_value,
    recovered_at=clock_timestamp() where operation=op.operation;
  return result_value;
end $$;

-- 0321 intended attention to survive the owner's ordinary off/on fence. Its
-- original branch ordered the disabled case first and reset recovery trust,
-- silently clearing that state. Preserve both stored attention and the
-- revoked/recovery-needed enrollment until the operator path above runs.
create or replace function atum.company_ai_configure(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents; prior atum_private.company_ai_config_requests;
  request_id uuid; expected_revision bigint; enabled_value boolean; result_value jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(
      p_input,array['schemaVersion','requestId','expectedRevision','enabled'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'requestId')
    or atum_private.json_int(p_input->'expectedRevision',1,9007199254740991) is null
    or jsonb_typeof(p_input->'enabled')<>'boolean' then raise exception 'matrix_invalid'; end if;
  perform atum_private.company_role_v13(p_actor,p_company);
  perform 1 from atum_private.company_workspaces where principal=p_company and owner=p_actor for update;
  if not found then raise exception 'matrix_denied'; end if;
  request_id:=(p_input->>'requestId')::uuid;
  expected_revision:=(p_input->>'expectedRevision')::bigint;
  enabled_value:=(p_input->>'enabled')::boolean;
  perform pg_advisory_xact_lock(hashtextextended(
    'company-ai-config:'||p_actor::text||':'||request_id::text,321));
  select * into prior from atum_private.company_ai_config_requests
    where actor=p_actor and request=request_id;
  if found then
    if prior.company<>p_company or prior.input<>p_input then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return prior.result;
  end if;
  select * into a from atum_private.company_ai_agents where company=p_company for update;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  if a.revision<>expected_revision then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
  if a.enabled is distinct from enabled_value then
    update atum_private.company_ai_agents set enabled=enabled_value,revision=revision+1,
      assignment_epoch=assignment_epoch+1,
      state=case when state='attention' then 'attention'
        when not enabled_value then 'paused' else 'preparing' end
      where company=p_company returning * into a;
    delete from atum_private.company_ai_leases where executor=a.executor;
    update atum_private.cloud_lease_generations set generation=generation+1 where agent=a.agent;
    if a.state<>'attention' then
      update atum_private.cloud_enrollments set state='provisioning',trust='pending'
        where executor=a.executor and kind='company_ai';
    end if;
    update atum_private.company_ai_channel_memberships membership set
      assignment_epoch=a.assignment_epoch,
      desired=enabled_value and exists(select 1 from atum_private.company_channels c
        where c.company=membership.company and c.id=membership.channel and c.state='active'),
      updated_at=clock_timestamp() where membership.company=p_company;
  end if;
  result_value:=atum_private.company_ai_view(p_actor,p_company);
  insert into atum_private.company_ai_config_requests(actor,request,company,input,result)
    values(p_actor,request_id,p_company,p_input,result_value);
  return result_value;
end $$;

revoke all on function atum.company_ai_identity_recovery_plan(text,uuid,uuid,uuid,uuid,text),
  atum.company_ai_identity_recover(text,uuid,uuid,uuid,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_ai_identity_recovery_plan(text,uuid,uuid,uuid,uuid,text),
  atum.company_ai_identity_recover(text,uuid,uuid,uuid,uuid,text)
  to service_role;
do $grant_operator$
begin
  if exists(select 1 from pg_roles where rolname='ledger_operator') then
    execute 'grant execute on function atum.company_ai_identity_recovery_plan(text,uuid,uuid,uuid,uuid,text),'
      ||' atum.company_ai_identity_recover(text,uuid,uuid,uuid,uuid,text) to ledger_operator';
  end if;
end
$grant_operator$;

commit;
