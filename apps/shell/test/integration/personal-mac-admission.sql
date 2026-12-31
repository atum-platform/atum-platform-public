-- Synthetic native setup in an empty disposable cluster only. Key material
-- is generated in memory by the test and only the public bytes enter SQL.
do $$
declare
  -- The joined proof uses the actual disposable MAS session and Matrix identities.
  source jsonb:=current_setting('test.matrix_source',true)::jsonb;
  human text:=coalesce(source->>'ownerUserId','@owner:authority.test');
  o uuid:= (atum.matrix_resolve_principal('https://authority.test/','01JDRVCMPNXQ7R8S9T0V2W3X4Y')->>'principal')::uuid;
  a uuid:=atum.matrix_assign_agent(o,'https://authority.test/',coalesce(source->>'masUser','01JDRVCMPNXQ7R8S9T0V2W3X4Z'),
    coalesce(source->>'agentUserId','@home-agent:authority.test'));
  x uuid:=coalesce((source->>'executorId')::uuid,gen_random_uuid()); d uuid:=gen_random_uuid(); b jsonb;
  k bytea:=decode(current_setting('test.identity'),'hex'); ak bytea:=extensions.gen_random_bytes(91);
  ms bigint:=floor(extract(epoch from clock_timestamp())*1000);
begin
  perform atum.matrix_human_user_record(o,'https://authority.test/','01JDRVCMPNXQ7R8S9T0V2W3X4Y',human);
  b:=atum.matrix_local_executor_begin(o,x,'enroll',a,'MAC-A');
  perform atum.matrix_executor_finish(o,x,(b->>'operationId')::uuid,coalesce(source->>'sessionId','PersonalMac'),clock_timestamp()+interval '30 minutes');
  insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
  values(d,o,'Mac A','15.3',k,atum_private.key_id(k),ak,atum_private.key_id(ak),human,
    'MAC-A',repeat('C',43),1,array['files','send_file'],array['test-controller'],'active');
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
  perform set_config('test.owner',o::text,true);
  perform set_config('test.agent',a::text,true);
end $$;
