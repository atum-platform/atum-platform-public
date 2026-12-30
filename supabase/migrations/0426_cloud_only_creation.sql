begin;
alter table atum_private.cloud_enrollments add column disclosure_basis text not null default 'presented' check(disclosure_basis in ('presented','service_policy'));
alter table atum_private.mobile_agent_lifecycle_requests add column disclosure_basis text not null default 'presented' check(disclosure_basis in ('presented','service_policy'));
alter table atum_private.cloud_consent_epochs add column disclosure_basis text not null default 'presented' check(disclosure_basis in ('presented','service_policy'));
alter table atum_private.cloud_consent_epochs alter column accepted_at drop not null;
do $guard$ begin
 if (select md5(prosrc) from pg_proc where oid='atum.cloud_enrollment_create(uuid,jsonb)'::regprocedure) is distinct from '6cc7161997c9fbebaddb94e44c682db5' then raise exception 'cloud-only: cloud_enrollment_create production body drift'; end if;
end $guard$;
CREATE OR REPLACE FUNCTION atum.cloud_enrollment_create(p_owner uuid, p_input jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare v_kind text:=p_input->>'kind'; v_agent uuid; v_request uuid; v_device text:=p_input->>'ownerDevice';
  v_disclosure integer; v_controller uuid; v_executor uuid:=gen_random_uuid(); v_enrollment atum_private.cloud_enrollments;
  v_hash text:=encode(extensions.digest(p_input::text,'sha256'),'hex'); v_access jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or v_kind not in ('cloud','owner_reader')
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-fA-F-]{36}$' or coalesce(p_input->>'disclosureVersion','') !~ '^[1-9][0-9]*$'
    or v_device is null or v_device !~ '^[!-~]{1,255}$'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('requestId','kind','agentPrincipal','ownerDevice','disclosureVersion','disclosureBasis'))
  then raise exception 'matrix_invalid'; end if;
  if coalesce(p_input->>'disclosureBasis','presented') not in ('presented','service_policy') then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid; v_disclosure:=(p_input->>'disclosureVersion')::integer;
  if v_kind='cloud' then
    if coalesce(p_input->>'agentPrincipal','') !~ '^[0-9a-fA-F-]{36}$' then raise exception 'matrix_invalid'; end if;
    v_agent:=(p_input->>'agentPrincipal')::uuid;
  elsif p_input ? 'agentPrincipal' then raise exception 'matrix_invalid'; end if;
  if v_kind='owner_reader' then raise exception 'matrix_denied' using detail='unsupported_kind'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  select * into v_enrollment from atum_private.cloud_enrollments where owner=p_owner and request_id=v_request for update;
  if found then
    if v_enrollment.request_hash<>v_hash then raise exception 'matrix_conflict'; end if;
return jsonb_build_object('enrollment',atum_private.cloud_enrollment_json(v_enrollment));
  end if;
  select atum.cloud_entitlement(p_owner) into v_access;
  if not atum_private.agent_home_cloud_only() and coalesce(v_access->>'effective','none')='none' then raise exception 'matrix_denied' using detail='entitlement_required'; end if;
  if not exists(select 1 from atum_private.cloud_disclosures d where d.kind=v_kind and d.active and d.version=v_disclosure)
    then raise exception 'matrix_denied' using detail='consent_required'; end if;
  if v_kind='cloud' and not exists(select 1 from atum.matrix_agents m join atum.assistants s on s.principal=m.principal and s.owner_principal=m.owner
      join atum.principals p on p.id=m.principal where m.owner=p_owner and m.principal=v_agent and m.app_id is null and p.state='active' and s.status='active')
  then raise exception 'matrix_denied'; end if;
  select c.id into v_controller from atum_private.cloud_controllers c where c.active and c.retired_at is null
    and (atum_private.agent_home_cloud_only() or (select count(*) from atum_private.cloud_enrollments e where e.controller=c.id and e.state not in ('revoking','revoked')) < c.capacity)
    order by case when atum_private.agent_home_cloud_only() then (select count(*) from atum_private.cloud_enrollments e where e.controller=c.id and e.state not in ('revoking','revoked')) else 0 end,c.created_at,c.id limit 1 for share skip locked;
  if v_controller is null then raise exception 'matrix_capacity' using detail='capacity_unavailable'; end if;
  -- Different owners must not both consume the last host slot. Use a non-waiting
  -- capacity lock after owner serialization, then count in a fresh statement.
  -- Controller authentication takes shared controller-row locks before an owner
  -- lock; upgrading this shared row here would invert that order.
  if atum_private.agent_home_cloud_only() then perform pg_advisory_xact_lock(hashtextextended('cloud-controller-capacity:'||v_controller::text,0)); end if;
  if not pg_try_advisory_xact_lock(hashtextextended('cloud-controller-capacity:'||v_controller::text,0))
  then raise exception 'matrix_capacity' using detail='capacity_unavailable'; end if;
  if not atum_private.agent_home_cloud_only() and (select count(*) from atum_private.cloud_enrollments e where e.controller=v_controller and e.state not in ('revoking','revoked'))
      >= (select c.capacity from atum_private.cloud_controllers c where c.id=v_controller)
  then raise exception 'matrix_capacity' using detail='capacity_unavailable'; end if;
  perform atum_private.matrix_owner_bound(p_owner,'create');
  insert into atum.matrix_executors(id,owner,agent,kind,device,operation_id,state)
    values(v_executor,p_owner,v_agent,v_kind,case when v_kind='cloud' then 'ATUM_AGENT_'||v_executor else 'ATUM_COMPANION_'||v_executor end,gen_random_uuid(),'creating');
  insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,owner_device,state,disclosure_basis)
    values(p_owner,v_agent,v_kind,v_executor,v_controller,v_request,v_hash,v_disclosure,v_device,'provisioning',coalesce(p_input->>'disclosureBasis','presented')) returning * into v_enrollment;
  insert into atum_private.cloud_consent_epochs(owner,kind,disclosure_version,disclosure_basis,accepted_at) values(p_owner,v_kind,v_disclosure,coalesce(p_input->>'disclosureBasis','presented'),case when coalesce(p_input->>'disclosureBasis','presented')='presented' then clock_timestamp() else null end)
    on conflict(owner,kind) do update set disclosure_version=excluded.disclosure_version,
      epoch=atum_private.cloud_consent_epochs.epoch+case when atum_private.cloud_consent_epochs.disclosure_version<>excluded.disclosure_version then 1 else 0 end,
      accepted_at=excluded.accepted_at,disclosure_basis=excluded.disclosure_basis
    where excluded.disclosure_basis='presented';
  if atum_private.agent_home_cloud_only() and (select count(*) from atum_private.cloud_enrollments e where e.controller=v_controller and e.state not in ('revoking','revoked')) >= (select capacity from atum_private.cloud_controllers where id=v_controller) then
    raise log 'cloud enrollment soft threshold reached for controller %',v_controller;
  end if;
return jsonb_build_object('enrollment',atum_private.cloud_enrollment_json(v_enrollment));
end $function$
;
do $guard$ begin
 if (select md5(prosrc) from pg_proc where oid='atum.mobile_agent_lifecycle_capability(uuid)'::regprocedure) is distinct from '1d03a31fa2dc4c3c58876eed711f0bb2' then raise exception 'cloud-only: mobile_agent_lifecycle_capability production body drift'; end if;
end $guard$;
CREATE OR REPLACE FUNCTION atum.mobile_agent_lifecycle_capability(p_owner uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare disclosure integer; access jsonb; reason text;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select version into disclosure from atum_private.cloud_disclosures
    where kind='cloud' and active order by version desc limit 1;
  access:=atum.cloud_entitlement(p_owner);
  if disclosure is null then reason:='not_offered';
  elsif not atum_private.agent_home_cloud_only() and coalesce(access->>'effective','none')='none' then reason:=coalesce(access->>'reason','entitlement_required');
  elsif (select count(*) from atum_private.matrix_agent_create_requests where owner=p_owner)>=50 then reason:='limit';
  elsif not exists(select 1 from atum_private.cloud_controllers c where c.active and c.retired_at is null
      and (atum_private.agent_home_cloud_only() or (select count(*) from atum_private.cloud_enrollments e where e.controller=c.id
        and e.state not in ('revoking','revoked'))<c.capacity)) then reason:='capacity_unavailable';
  end if;
  return jsonb_strip_nulls(jsonb_build_object('profile','atum.agent-lifecycle/1',
    'available',reason is null,'disclosureVersion',disclosure,'reason',reason));
end $function$
;
do $guard$ begin
 if (select md5(prosrc) from pg_proc where oid='atum.mobile_agent_lifecycle_begin(uuid,jsonb)'::regprocedure) is distinct from 'a903c9718df914864469c63e4790c1e1' then raise exception 'cloud-only: mobile_agent_lifecycle_begin production body drift'; end if;
end $guard$;
CREATE OR REPLACE FUNCTION atum.mobile_agent_lifecycle_begin(p_owner uuid, p_input jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare request_id uuid; name text; owner_device text; disclosure integer; fingerprint text;
  row atum_private.mobile_agent_lifecycle_requests;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input-'disclosureBasis') k)
      is distinct from array['disclosureVersion','displayName','ownerDevice','requestId']::text[]
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'disclosureVersion')<>'number'
    or (p_input->>'disclosureVersion') !~ '^[1-9][0-9]{0,8}$'
  then raise exception 'matrix_invalid'; end if;
  if coalesce(p_input->>'disclosureBasis','presented') not in ('presented','service_policy') then raise exception 'matrix_invalid'; end if;
  request_id:=(p_input->>'requestId')::uuid;
  name:=btrim(p_input->>'displayName'); owner_device:=p_input->>'ownerDevice';
  disclosure:=(p_input->>'disclosureVersion')::integer;
  if name is null or char_length(name) not between 1 and 40 or name ~ '[\x00-\x1F\x7F]'
    or owner_device is null or owner_device !~ '^[!-~]{1,255}$'
    or not exists(select 1 from atum_private.cloud_disclosures
      where kind='cloud' and active and version=disclosure)
  then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  fingerprint:=encode(extensions.digest(convert_to((jsonb_build_object(
    'displayName',name,'ownerDevice',owner_device,'disclosureVersion',disclosure) || case when coalesce(p_input->>'disclosureBasis','presented')='service_policy' then '{"disclosureBasis":"service_policy"}'::jsonb else '{}'::jsonb end)::text,'utf8'),'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.mobile-agent-lifecycle:'||p_owner::text||':'||request_id::text,232));
  select * into row from atum_private.mobile_agent_lifecycle_requests
    where owner=p_owner and request=request_id for update;
  if found then
    if row.input_hash<>fingerprint then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  else
    insert into atum_private.mobile_agent_lifecycle_requests(
      owner,request,input_hash,display_name,owner_device,disclosure_version,disclosure_basis)
    values(p_owner,request_id,fingerprint,name,owner_device,disclosure,coalesce(p_input->>'disclosureBasis','presented')) returning * into row;
  end if;
  return jsonb_build_object('requestId',row.request,'displayName',row.display_name,
    'ownerDevice',row.owner_device,'disclosureVersion',row.disclosure_version,'disclosureBasis',row.disclosure_basis,
    'agentPrincipal',row.agent,'assistantId',row.assistant,'enrollmentId',row.enrollment);
end $function$
;
do $guard$ begin
 if (select md5(prosrc) from pg_proc where oid='atum.mobile_agent_lifecycle_resume(uuid,uuid)'::regprocedure) is distinct from 'bbcf7ee966c62f527a719dae2574577f' then raise exception 'cloud-only: mobile_agent_lifecycle_resume production body drift'; end if;
end $guard$;
CREATE OR REPLACE FUNCTION atum.mobile_agent_lifecycle_resume(p_owner uuid, p_request uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare row atum_private.mobile_agent_lifecycle_requests;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found or p_request is null then raise exception 'matrix_denied'; end if;
  select * into row from atum_private.mobile_agent_lifecycle_requests
    where owner=p_owner and request=p_request;
  if not found then raise exception 'matrix_not_found'; end if;
  return jsonb_build_object('requestId',row.request,'displayName',row.display_name,
    'ownerDevice',row.owner_device,'disclosureVersion',row.disclosure_version,'disclosureBasis',row.disclosure_basis,
    'agentPrincipal',row.agent,'assistantId',row.assistant,'enrollmentId',row.enrollment);
end $function$
;
do $guard$ begin
 if (select md5(prosrc) from pg_proc where oid='atum_private.cloud_enrollment_json(atum_private.cloud_enrollments)'::regprocedure) is distinct from '4caa285283a3622792019108de7a4625' then raise exception 'cloud-only: cloud_enrollment_json production body drift'; end if;
end $guard$;
CREATE OR REPLACE FUNCTION atum_private.cloud_enrollment_json(p_enrollment atum_private.cloud_enrollments)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  select jsonb_strip_nulls(jsonb_build_object('enrollmentId',p_enrollment.id,'kind',p_enrollment.kind,
    'agentPrincipal',p_enrollment.agent,'executorId',p_enrollment.executor,'deviceId',x.device,
    'state',p_enrollment.state,'trust',p_enrollment.trust,'disclosureVersion',p_enrollment.disclosure_version,
    'disclosureBasis',p_enrollment.disclosure_basis,'ownerDevice',p_enrollment.owner_device,'handoffUntil',case when p_enrollment.handoff_until is null then null else floor(extract(epoch from p_enrollment.handoff_until)*1000) end,
    'conversationReady',p_enrollment.kind='cloud' and p_enrollment.state='active' and p_enrollment.trust='trusted' and exists(
      select 1 from atum_private.matrix_executor_leases l
        join atum_private.matrix_lease_attempts t on t.executor=l.executor and t.owner=l.owner and t.agent=l.agent
      where l.owner=p_enrollment.owner and l.agent=p_enrollment.agent and l.executor=p_enrollment.executor
        and l.expires_at>statement_timestamp() and t.attempted_at>=l.acquired_at
        and t.readiness->'agentConversation'='true'::jsonb),
    'createdAt',floor(extract(epoch from p_enrollment.created_at)*1000),'updatedAt',floor(extract(epoch from p_enrollment.updated_at)*1000)))
  from atum.matrix_executors x where x.id=p_enrollment.executor;
$function$
;
do $guard$ begin
 if (select md5(prosrc) from pg_proc where oid='atum.cloud_signup_begin(uuid,uuid,integer,uuid)'::regprocedure) is distinct from '65e3c59287bcdf893f39a88e86f94362' then raise exception 'cloud-only: cloud_signup_begin production body drift'; end if;
end $guard$;
CREATE OR REPLACE FUNCTION atum.cloud_signup_begin(p_owner uuid, p_request uuid, p_disclosure integer, p_agent uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare v_assistant atum.assistants; v_enrollment atum_private.cloud_enrollments;
  v_row atum_private.mobile_agent_lifecycle_requests; v_name text; v_fingerprint text;
begin
  if p_owner is null or p_request is null or p_disclosure is null or p_disclosure<1
    then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  -- The same lock family as 0233's lifecycle functions, so a concurrent room binding or replay serializes.
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.mobile-agent-lifecycle:'||p_owner::text||':'||p_request::text,232));
  -- Only the owner's active DEFAULT agent: never a created agent, an app proxy, a retired or foreign one.
  select a.* into v_assistant from atum.assistants a
    join atum.matrix_agents m on m.owner=a.owner_principal and m.principal=a.principal and m.app_id is null
    join atum.principals p on p.id=a.principal and p.state='active'
    where a.owner_principal=p_owner and a.is_default and a.status='active'
    order by a.created_at,a.id limit 1;
  if not found or (p_agent is not null and p_agent<>v_assistant.principal)
    then raise exception 'matrix_denied'; end if;
  if not exists(select 1 from atum_private.cloud_disclosures where kind='cloud' and active and version=p_disclosure)
    then raise exception 'matrix_denied' using detail='consent_required'; end if;
  select * into v_enrollment from atum_private.cloud_enrollments
    where owner=p_owner and agent=v_assistant.principal and kind='cloud' and request_id=p_request
      and state not in ('revoking','revoked') for update;
  if not found then raise exception 'matrix_denied' using detail='cloud_enrollment_required'; end if;
  if v_enrollment.disclosure_version<>p_disclosure
    then raise exception 'matrix_denied' using detail='consent_required'; end if;
  v_fingerprint:=encode(extensions.digest(convert_to(jsonb_build_object('agent',v_assistant.principal,
    'default',true,'ownerDevice',v_enrollment.owner_device,'disclosureVersion',p_disclosure,'disclosureBasis',v_enrollment.disclosure_basis)::text,'utf8'),'sha256'),'hex');
  select * into v_row from atum_private.mobile_agent_lifecycle_requests
    where owner=p_owner and request=p_request for update;
  if found then
    if v_row.input_hash<>v_fingerprint or v_row.agent is distinct from v_assistant.principal
      or v_row.enrollment is distinct from v_enrollment.id then raise exception 'matrix_conflict' using errcode='PT409'; end if;
    return atum.mobile_agent_lifecycle_resume(p_owner,p_request);
  end if;
  v_name:=coalesce(nullif(btrim(left(v_assistant.display_name,40)),''),'Atum');
  insert into atum_private.mobile_agent_lifecycle_requests(owner,request,input_hash,display_name,owner_device,
    disclosure_version,agent,assistant,enrollment,disclosure_basis)
  values(p_owner,p_request,v_fingerprint,v_name,v_enrollment.owner_device,p_disclosure,
    v_assistant.principal,v_assistant.id,v_enrollment.id,v_enrollment.disclosure_basis);
  -- A change to the enrollment row advances its change_id (0159's trigger): the controller, which may
  -- already have read this enrollment without the bootstrap bit, sees it again on its next assignments poll.
  update atum_private.cloud_enrollments set updated_at=clock_timestamp() where id=v_enrollment.id;
  return atum.mobile_agent_lifecycle_resume(p_owner,p_request);
end $function$
;
create function atum.agent_home_cloud_only_pending(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not exists(select 1 from atum.principals where id=p_owner and kind='human' and state='active') then raise exception 'matrix_denied'; end if;
 return (select coalesce(jsonb_agg(jsonb_build_object('requestId',r.request)),'[]'::jsonb)
 from atum_private.mobile_agent_lifecycle_requests r left join atum_private.cloud_enrollments e on e.id=r.enrollment
 where r.owner=p_owner and r.owner_device='atum-agent-create' and (e.id is null or e.state not in ('revoking','revoked') and e.trust<>'trusted'));
end $$;
revoke all on function atum.agent_home_cloud_only_pending(uuid) from public,anon,authenticated;
grant execute on function atum.agent_home_cloud_only_pending(uuid) to service_role;
do $$ begin if (select md5(prosrc) from pg_proc where oid='atum_private.cloud_consent_current(uuid,text,integer)'::regprocedure) is distinct from 'f2a8647fbcc549bb18b2742a7c81f609' then raise exception '0426 consent body drift'; end if; end $$;
CREATE OR REPLACE FUNCTION atum_private.cloud_consent_current(p_owner uuid, p_kind text, p_version integer)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  select exists(select 1 from atum_private.cloud_disclosures d join atum_private.cloud_consent_epochs c
    on c.kind=d.kind and c.disclosure_version=d.version
    where d.kind=p_kind and d.active and d.version=p_version and c.owner=p_owner)
  or (atum_private.agent_home_cloud_only() and exists(select 1 from atum_private.cloud_disclosures d
    join atum_private.cloud_enrollments e on e.kind=d.kind and e.disclosure_version=d.version
    where d.kind=p_kind and d.active and d.version=p_version and e.owner=p_owner
      and e.disclosure_basis='service_policy' and e.state not in ('revoking','revoked')));
$function$
;
commit;
