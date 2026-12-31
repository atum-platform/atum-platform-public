-- Disposable prerequisites. The node test verifies both signatures before
-- supplying test.enrollment. SQL-only consumers use the 0180 public test keys.
do $$
declare
  source jsonb:=current_setting('test.matrix_source',true)::jsonb;
  human text:=coalesce(source->>'ownerUserId','@owner:authority.test');
  subject text:=coalesce(source->>'ownerSubject','01JDRVCMPNXQ7R8S9T0V2W3X4Y');
  o uuid:= (atum.matrix_resolve_principal('https://authority.test/',subject)->>'principal')::uuid;
  a uuid:=atum.matrix_assign_agent(o,'https://authority.test/',coalesce(source->>'masUser','01JDRVCMPNXQ7R8S9T0V2W3X4Z'),
    coalesce(source->>'agentUserId','@home-agent:authority.test'));
  controller uuid:=gen_random_uuid();
  k bytea:=decode('MCowBQYDK2VwAyEAnrQg2n17oVay5fm66qtS9evHUu664MYQ6tZNNndIgIY=','base64');
  body jsonb:=current_setting('test.enrollment',true)::jsonb;
begin
  perform atum.matrix_human_user_record(o,'https://authority.test/',subject,human);
  if not exists(select from atum_private.cloud_controller_signing_keys where key_id=atum_private.key_id(k)) then
    insert into atum_private.cloud_controllers(id) values(controller);
    insert into atum_private.cloud_controller_signing_keys(controller,key_id,public_key,state)
      values(controller,atum_private.key_id(k),k,'active');
  end if;
  if body is null then
    body:=jsonb_build_object('deviceServiceId',gen_random_uuid(),'displayName','Mac A','platform','macos','osVersion','15.3',
      'identityKey',atum_private.b64u(decode(current_setting('test.identity'),'hex')),
      'approvalKey',coalesce(current_setting('test.approval',true),'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzQA1jzcQW-YCPTcj-Z8_Jl0nUInMgICzWUqAudHJQ70kwSRyJu8CrB760jBeO10g_h2M4NNBV3kr-Km2RkhBtQ'),
      'matrix',jsonb_build_object('userId',human,'deviceId',coalesce(source->>'hostDevice','MAC-A'),'fingerprint',repeat('C',43)),
      'enrollmentEpoch',1,'scopes',array['files','send_file'],'controllerKeys',array[atum_private.key_id(k)],
      'issuedAt',floor(extract(epoch from clock_timestamp())*1000));
  end if;
  if atum.device_service_enroll(o,body,false)->>'outcome' is distinct from 'enrolled'
    then raise exception 'service missing'; end if;
  perform set_config('test.owner',o::text,true);
  perform set_config('test.agent',a::text,true);
  perform set_config('test.service',body->>'deviceServiceId',true);
end $$;

-- Synthetic MAS only. The operator commits enrollment before contacting MAS.
do $$
declare
  source jsonb:=current_setting('test.matrix_source',true)::jsonb;
  o uuid:=current_setting('test.owner')::uuid; a uuid:=current_setting('test.agent')::uuid;
  d uuid:=current_setting('test.service')::uuid; x uuid:=coalesce((source->>'executorId')::uuid,gen_random_uuid());
  r text:=coalesce(source->>'roomId','!dm:authority.test'); b jsonb;
begin
  b:=atum_private.personal_mac_enroll(o,a,d,x,r);
  if b->>'deviceId' is distinct from 'ATUM_MAC_'||x::text or b->>'action' is distinct from 'create'
    then raise exception 'unexpected binding'; end if;
  if atum_private.personal_mac_finish(o,x,(b->>'operationId')::uuid,coalesce(source->>'sessionId','PersonalMac'),
      clock_timestamp()+interval '30 minutes') is not true then raise exception 'finish refused'; end if;
  perform atum_private.personal_mac_initialize(o,a,d,x,r);
  perform set_config('test.executor',x::text,true);
end $$;

-- Post-registration lease, home and synthetic Work facts.
do $$
declare
  o uuid:=current_setting('test.owner')::uuid; a uuid:=current_setting('test.agent')::uuid;
  d uuid:=current_setting('test.service')::uuid; x uuid:=current_setting('test.executor')::uuid;
  ms bigint:=floor(extract(epoch from clock_timestamp())*1000);
begin
  if atum.matrix_executor_lease(o,jsonb_build_object('operation','acquire','executorId',x,'protocol',2))->>'held'
    is distinct from 'true' then raise exception 'lease missing'; end if;
  perform atum.matrix_agent_home_read(o,a);
  insert into atum_private.work_routes(device_service_id,enrollment_epoch,route_epoch,route_state,grant_accepted_ms,grant_epoch)
    values(d,1,1,'open',ms,1);
  insert into atum_private.work_agent_state(device_service_id,agent_principal,announced,generation) values(d,a,true,1);
  insert into atum_private.work_grants(device_service_id,agent_principal,sealed,key_version,agent_generation,route_epoch,minted_ms,expires_ms)
    values(d,a,'v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',16),1,1,1,ms,ms+600000);
  insert into atum_private.work_device_liveness(device_service_id,enrollment_epoch,route_epoch,tunnel_state)
    values(d,1,1,'online');
  insert into atum_private.work_phone_hosts(device_service_id,owner_principal,enrollment_epoch,route_epoch,environment_id,
    environment_key_pem,endpoint,statement,signature,environment_signature,issued_at_ms,expires_at_ms)
    values(d,o,1,1,coalesce(current_setting('test.work_id', true)::uuid,gen_random_uuid()),
      current_setting('test.environment'),'https://mac.test','{}',repeat('A',86),'fixture',ms,ms+600000);
  insert into atum_private.work_subscription_facts(device_service_id,provider,state,observed_ms)
    values(d,'codex','connected',ms);
  perform atum.device_service_work_account_consent_set(o,'{"operation":"work_account_consent_set","alsoWhenScheduled":false}');
  perform atum.device_service_work_selection_set(o,jsonb_build_object('operation','work_selection_set','agentPrincipal',a,
    'expectedRevision',coalesce((select revision from atum_private.matrix_model_choices where agent=a),0),
    'selection',jsonb_build_object('provider','atum-work','plan','codex',
      'model',coalesce(current_setting('test.work_model',true),'fixture'),'deviceServiceId',d)));
end $$;
