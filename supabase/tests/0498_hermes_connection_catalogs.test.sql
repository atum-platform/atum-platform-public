-- 0498: Hermes signed catalogs retain legacy authority and revision guards.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $fn$
declare v_state text; v_message text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_message=message_text;
  return v_state||':'||v_message;
end $fn$;

create function pg_temp.owner_meta(p_request uuid,p_surface text default 'phone') returns jsonb language sql as $fn$
  select jsonb_build_object('requestId',p_request,'surface',p_surface,'authenticatedChannel',p_surface)
$fn$;

create function pg_temp.choice(p_device uuid,p_connection text default 'conn_codexplan00000001') returns jsonb language sql as $fn$
  select jsonb_build_object('destination','mac:'||p_device::text,'deviceServiceId',p_device,
    'source','chatgpt_plan','connectionRef',p_connection,'model','gpt-5.6-luna','effort','medium')
$fn$;

create function pg_temp.catalog_input(p_device uuid,p_publish uuid,p_key uuid,p_content text,
  p_client_revision bigint,p_home_epoch bigint,p_move uuid default null,p_connection text default 'conn_codexplan00000001')
returns jsonb language sql as $fn$
  select jsonb_build_object('meta',jsonb_build_object('requestId',gen_random_uuid(),'commandId',gen_random_uuid(),
      'signer','mac_executor','signerKeyId',(select identity_key_id from atum_private.device_services where device_service_id=p_device),
      'deviceServiceId',p_device,'sequence',1,
      'issuedAt',floor(extract(epoch from clock_timestamp()-interval '1 second')*1000)::bigint,
      'expiresAt',floor(extract(epoch from clock_timestamp()+interval '1 minute')*1000)::bigint,
      'nonce',repeat('C',43),'signature',repeat('B',86)),
    'publishId',p_publish,'idempotencyKey',p_key,'deviceServiceId',p_device,
    'ownerUserId','@owner:placement-s1.test','agentPrincipal',current_setting('s1.agent'),
    'homeId',current_setting('s1.home'),'homeEpoch',p_home_epoch,'activeMoveId',p_move,
    'clientCatalogRevision',p_client_revision,'contentSha256',p_content,
    'generatedAtPlatformEstimate',floor(extract(epoch from clock_timestamp())*1000)::bigint,
    'freshUntilPlatform',floor(extract(epoch from clock_timestamp()+interval '1 minute')*1000)::bigint,
    'connections',jsonb_build_array(jsonb_build_object('connectionRef',p_connection,'source','chatgpt_plan',
      'providerLabel','ChatGPT','state','available','models',jsonb_build_array(jsonb_build_object(
        'model','gpt-5.6-luna','modelLabel','GPT-5.6 Luna','efforts',jsonb_build_array('low','medium','high','max'),
        'defaultEffort','medium')))))
$fn$;

select set_config('s1.owner',atum.matrix_resolve_principal('https://placement-s1.test/','OWNER')->>'principal',true);
select set_config('s1.agent',atum.matrix_assign_agent(current_setting('s1.owner')::uuid,
  'https://placement-s1.test/','agent','@agent:placement-s1.test')::text,true);
select atum.matrix_human_user_record(current_setting('s1.owner')::uuid,'https://placement-s1.test/',
  'OWNER','@owner:placement-s1.test');
select set_config('s1.executor','30200000-0000-4000-8000-000000000001',true);
select set_config('s1.device_a','30200000-0000-4000-8000-000000000002',true);
select set_config('s1.device_b','30200000-0000-4000-8000-000000000003',true);
select set_config('s1.executor_b','30200000-0000-4000-8000-000000000004',true);
select set_config('s1.begin',atum.matrix_local_executor_begin(current_setting('s1.owner')::uuid,
  current_setting('s1.executor')::uuid,'enroll',current_setting('s1.agent')::uuid,'MAC-PLACEMENT-S1')::text,true);
select atum.matrix_executor_finish(current_setting('s1.owner')::uuid,current_setting('s1.executor')::uuid,
  (current_setting('s1.begin')::jsonb->>'operationId')::uuid,'PlacementS1',clock_timestamp()+interval '1 hour');

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at)
select device,current_setting('s1.owner')::uuid,label,'26.7.0',identity_key,atum_private.key_id(identity_key),
  approval_key,atum_private.key_id(approval_key),'@owner:placement-s1.test',matrix_device,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active',created_at
from (values
  (current_setting('s1.device_a')::uuid,'Mac A',decode(repeat('31',91),'hex'),decode(repeat('32',91),'hex'),
    current_setting('s1.begin')::jsonb->>'deviceId','2026-10-25T01:00:00Z'::timestamptz),
  (current_setting('s1.device_b')::uuid,'Mac mini',decode(repeat('41',91),'hex'),decode(repeat('42',91),'hex'),
    'MAC-PLACEMENT-S1-B','2026-10-25T01:01:00Z'::timestamptz)
) rows(device,label,identity_key,approval_key,matrix_device,created_at);
insert into atum.matrix_executors(id,owner,agent,kind,device,host_device,operation_id,state,expires_at)
values(current_setting('s1.executor_b')::uuid,current_setting('s1.owner')::uuid,
  current_setting('s1.agent')::uuid,'local','ATUM_AGENT_PLACEMENT_TARGET','MAC-PLACEMENT-S1-B',
  gen_random_uuid(),'active',clock_timestamp()+interval '1 hour');

select set_config('s1.grant',atum.matrix_executor_lease(current_setting('s1.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('s1.executor'),'protocol',2))::text,true);
select set_config('s1.home',atum.matrix_agent_home_read(current_setting('s1.owner')::uuid,
  current_setting('s1.agent')::uuid)->>'homeId',true);
insert into atum_private.agent_home_readiness(home_id,location_kind,location_device_service_id,home_epoch,
  received_at_platform,reported_at_local_ms,last_ready_at_platform,reachable,power_state,
  home_accessible,runtime_usable,matrix_intake_working)
select current_setting('s1.home')::uuid,'mac',current_setting('s1.device_a')::uuid,1,
  observed,floor(extract(epoch from observed)*1000)::bigint,observed,true,'awake',true,true,true
from (select clock_timestamp() observed) time;

-- No legacy Mac executor is serving. The legacy branch must still refuse this.
update atum.matrix_executors set state='revoked' where agent=current_setting('s1.agent')::uuid;
select is(atum.agent_home_catalog_ingest(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
 pg_temp.catalog_input(current_setting('s1.device_b')::uuid,gen_random_uuid(),gen_random_uuid(),repeat('d',64),1,1),true)->>'reason',
 'stale_home','legacy catalog still requires its local executor');
insert into atum_private.agent_runtime_hosts values('49700000-0000-4000-8000-000000000001','49700000-0000-4000-8000-000000000002',repeat('a',64));
insert into atum_private.agent_runtime_placement_hosts(computer,capacity,enabled,image,home_root,credential_binding)
 values('49700000-0000-4000-8000-000000000001',2,true,'image:test','/owners','binding');
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,desired)
 values(current_setting('s1.agent')::uuid,current_setting('s1.owner')::uuid,'hermes',1,
 '49700000-0000-4000-8000-000000000001','49700000-0000-4000-8000-000000000002','running');
insert into atum_private.agent_runtime_placements(agent,owner,computer,disclosure_version,state)
 values(current_setting('s1.agent')::uuid,current_setting('s1.owner')::uuid,'49700000-0000-4000-8000-000000000001',1,'active');
select set_config('s1.native_catalog',atum.agent_home_catalog_ingest(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
 pg_temp.catalog_input(current_setting('s1.device_b')::uuid,gen_random_uuid(),gen_random_uuid(),repeat('d',64),1,1),true)::text,true);
select is(current_setting('s1.native_catalog')::jsonb->>'outcome','accepted','native catalog accepted without local executor');
select is(atum.agent_home_catalog_read(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,current_setting('s1.device_b')::uuid)->>'freshness','fresh','catalog remains truthful and readable');
select throws_ok(format('select atum.agent_home_catalog_ingest(%L,%L,%L::jsonb,false)',current_setting('s1.owner'),current_setting('s1.agent'),
 pg_temp.catalog_input(current_setting('s1.device_b')::uuid,gen_random_uuid(),gen_random_uuid(),repeat('d',64),1,1)::text),'22023','agent_home_invalid','signature guard retained');
-- Equal revision with different bytes and lower revisions are both stale.
select is(atum.agent_home_catalog_ingest(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
 pg_temp.catalog_input(current_setting('s1.device_b')::uuid,gen_random_uuid(),gen_random_uuid(),repeat('e',64),1,1),true)->>'reason',
 'stale_catalog_revision','Hermes refuses conflicting equal catalog revision');
select is(atum.agent_home_catalog_ingest(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
 pg_temp.catalog_input(current_setting('s1.device_b')::uuid,gen_random_uuid(),gen_random_uuid(),repeat('d',64),0,1),true)->>'reason',
 'stale_catalog_revision','Hermes refuses stale catalog revision');
-- Revocation is checked inside a savepoint: device_services requires revoked_at exactly when revoked, and
-- revocation retires keys, so the device is restored by rollback rather than reactivated.
savepoint revoked_device;
update atum_private.device_services set state='revoked',revoked_at=clock_timestamp() where device_service_id=current_setting('s1.device_b')::uuid;
select is(atum.agent_home_catalog_ingest(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
 pg_temp.catalog_input(current_setting('s1.device_b')::uuid,gen_random_uuid(),gen_random_uuid(),repeat('d',64),2,1),true)->>'reason',
 'stale_home','Hermes refuses revoked publishing device');
rollback to savepoint revoked_device;
update atum_private.agent_runtime_placements set state='revoked' where agent=current_setting('s1.agent')::uuid;
select is(atum.agent_home_catalog_ingest(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
 pg_temp.catalog_input(current_setting('s1.device_b')::uuid,gen_random_uuid(),gen_random_uuid(),repeat('d',64),2,1),true)->>'reason','stale_home','revoked enrollment cannot bypass executor check');
select throws_ok(format('select atum.agent_home_catalog_ingest(%L,%L,%L::jsonb,true)',gen_random_uuid(),current_setting('s1.agent'),
 pg_temp.catalog_input(current_setting('s1.device_b')::uuid,gen_random_uuid(),gen_random_uuid(),repeat('d',64),2,1)::text),'42501','agent_home_denied','foreign catalog owner refused');
select * from finish();
rollback;
