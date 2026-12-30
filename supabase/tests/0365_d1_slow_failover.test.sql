-- D1 owner fallback policy, backfill and observe-first slow failover.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql
select atum.matrix_human_user_record(current_setting('f.owner')::uuid,'https://authority.test/',
  '01JDRVCMPNXQ7R8S9T0V2W3X4Y','@owner:authority.test');

create function pg_temp.owner_meta(p_request uuid) returns jsonb language sql as $fn$
  select jsonb_build_object('requestId',p_request,'surface','phone','authenticatedChannel','phone')
$fn$;

create function pg_temp.mac_choice(p_device uuid) returns jsonb language sql as $fn$
  select jsonb_build_object('destination','mac:'||p_device::text,'deviceServiceId',p_device,
    'source','chatgpt_plan','connectionRef','conn_codexplan00000001',
    'model','gpt-5.6-luna','effort','medium')
$fn$;

create function pg_temp.accepted(p_preflight jsonb) returns jsonb language sql as $fn$
  select jsonb_build_object('preflightId',p_preflight#>>'{common,preflightId}',
    'preflightRevision',(p_preflight#>>'{common,preflightRevision}')::bigint,
    'expiresAtPlatform',(p_preflight#>>'{common,expiresAtPlatform}')::bigint,
    'featureInventoryRevision',(p_preflight#>>'{common,featureInventoryRevision}')::bigint,
    'catalogRevision',(p_preflight#>>'{common,catalogRevision}')::bigint,
    'chosenModel',p_preflight#>'{common,chosenModel}',
    'featureLosses',p_preflight#>'{common,featureLosses}',
    'lastCheckpointAtPlatform',p_preflight#>'{common,lastCheckpointAtPlatform}',
    'conversationOverrideCount',(p_preflight#>>'{common,conversationOverrideCount}')::integer,
    'checkpointLoss',p_preflight#>'{common,checkpointLoss}')
$fn$;

select set_config('c.controller_key',(select atum_private.key_id(public_key) from (
  select decode('302a300506032b6570032100'||repeat('66',32),'hex') public_key) key),true);
insert into atum_private.cloud_controller_signing_keys(key_id,controller,public_key,state)
values(current_setting('c.controller_key'),'16100000-0000-4000-8000-000000000001',
  decode('302a300506032b6570032100'||repeat('66',32),'hex'),'active');
update atum_private.cloud_runtime_revisions
  set capabilities=capabilities||'"atum.agent-home/2.4"'::jsonb where revision='64d4840438';
update atum_private.cloud_file_lease_attestations
  set capabilities=capabilities||'"atum.agent-home/2.4"'::jsonb
  where agent=current_setting('f.agent')::uuid;

insert into atum_private.cloud_agent_home(agent_principal,owner_principal,generation,manifest_key,
  manifest_sha256,size_bytes,image_digest,config_digest,quiesced,parent_generation,
  committed_lease_generation,committed_invocation,committed_at)
values(current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,2,
  'v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/generations/2.manifest',
  repeat('2',64),200,'sha256:'||repeat('3',64),'sha256:'||repeat('4',64),true,1,1,null,clock_timestamp());

select set_config('c.device','36500000-0000-4000-8000-000000000001',true);
select set_config('c.local_executor','36500000-0000-4000-8000-000000000002',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
values(current_setting('c.device')::uuid,current_setting('f.owner')::uuid,'Failover Mac','26.7.0',
  decode(repeat('71',91),'hex'),atum_private.key_id(decode(repeat('71',91),'hex')),
  decode(repeat('72',91),'hex'),atum_private.key_id(decode(repeat('72',91),'hex')),
  (select matrix_user from atum_private.human_matrix_users where principal=current_setting('f.owner')::uuid),
  'D1-FAILOVER-MAC','KQ0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,
  array['terminal','computer'],array[current_setting('c.controller_key')],'active');
insert into atum.matrix_executors(id,owner,agent,kind,device,host_device,session_id,operation_id,state,expires_at)
values(current_setting('c.local_executor')::uuid,current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,'local','D1-FAILOVER-MAC','D1-FAILOVER-MAC',
  'D1FailoverSession',gen_random_uuid(),'active',clock_timestamp()+interval '2 hours');

select set_config('c.home',atum.matrix_agent_home_read(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid)->>'homeId',true);
insert into atum_private.matrix_execution_policies(agent,owner,revision,destination_order,
  disabled,legacy_answering_mode,updated_at)
values(current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,1,
  array['cloud','mac:'||current_setting('c.device')],
  array['mac:'||current_setting('c.device')],'cloud',clock_timestamp())
on conflict(agent) do update set destination_order=excluded.destination_order,
  disabled=excluded.disabled,revision=excluded.revision,updated_at=excluded.updated_at;
update atum_private.agent_home_policies
  set fallback_order=jsonb_build_array(jsonb_build_object('destination',jsonb_build_object('kind','cloud'),
    'enabled',true)) where agent_principal=current_setting('f.agent')::uuid;

select is(atum_private.agent_home_fallback_order_backfill()::text,'1',
  'backfill rewrites the saved execution order once');
select is((select fallback_order->0->>'kind' from atum_private.agent_home_policies
    where agent_principal=current_setting('f.agent')::uuid),'cloud',
  'backfill preserves the saved first destination');
select is((select fallback_order->1->>'deviceServiceId' from atum_private.agent_home_policies
    where agent_principal=current_setting('f.agent')::uuid),current_setting('c.device'),
  'backfill resolves the active stable device-service ID');
select is((select fallback_order->1->>'enabled' from atum_private.agent_home_policies
    where agent_principal=current_setting('f.agent')::uuid),'false',
  'backfill preserves the legacy disabled entry');

select set_config('c.policy_request',jsonb_build_object('operation','fallback_order',
  'requestId','36500000-0000-4000-8000-000000000010',
  'idempotencyKey','36500000-0000-4000-8000-000000000011',
  'expectedPolicyRevision',(select revision from atum_private.agent_home_policies
    where agent_principal=current_setting('f.agent')::uuid),
  'fallbackOrder',jsonb_build_array(jsonb_build_object('kind','cloud','enabled',true),
    jsonb_build_object('kind','mac','deviceServiceId',current_setting('c.device'),'enabled',true)))::text,true);
select is(atum.agent_home_owner_fallback_order(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,current_setting('c.policy_request')::jsonb)->>'outcome','applied',
  'owner fallback-order CAS applies active destinations');
select is(atum.agent_home_owner_fallback_order(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,current_setting('c.policy_request')::jsonb)->>'outcome','replay',
  'fallback-order idempotent replay returns the stored effect');
select is(atum.agent_home_owner_fallback_order(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,jsonb_build_object('operation','fallback_order',
    'requestId',gen_random_uuid(),'idempotencyKey',gen_random_uuid(),
    'expectedPolicyRevision',(select revision from atum_private.agent_home_policies
      where agent_principal=current_setting('f.agent')::uuid),
    'fallbackOrder',jsonb_build_array(jsonb_build_object('kind','mac',
      'deviceServiceId','36500000-0000-4000-8000-000000000099','enabled',false))))->>'reason',
  'unknown_destination','fallback-order rejects a non-active device even when disabled');

insert into atum_private.agent_home_connection_catalogs(owner_principal,agent_principal,
  device_service_id,home_id,home_epoch,active_move_id,client_catalog_revision,catalog_revision,
  content_sha256,connections,received_at_platform,effective_generated_at_platform,effective_fresh_until_platform)
values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,current_setting('c.device')::uuid,
  current_setting('c.home')::uuid,1,null,1,1,repeat('c',64),jsonb_build_array(
    jsonb_build_object('connectionRef','conn_codexplan00000001','source','chatgpt_plan',
      'providerLabel','ChatGPT','state','available','models',jsonb_build_array(
        jsonb_build_object('model','gpt-5.6-luna','modelLabel','GPT-5.6 Luna',
          'efforts',jsonb_build_array('low','medium','high','max'),'defaultEffort','medium')))),
  clock_timestamp(),clock_timestamp(),clock_timestamp()+interval '30 minutes');
insert into atum_private.agent_home_readiness(home_id,location_kind,location_device_service_id,
  home_epoch,received_at_platform,reported_at_local_ms,last_ready_at_platform,reachable,power_state,
  home_accessible,runtime_usable,matrix_intake_working)
select current_setting('c.home')::uuid,'cloud',null,1,clock_timestamp(),
  floor(extract(epoch from clock_timestamp())*1000)::bigint,
  clock_timestamp()-interval '16 minutes',false,'unknown',false,false,false;
insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,
  request_hash,origin_kind,sender_device,state)
values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'matrix','!d1:test',
  '$d1-failover',repeat('d',64),'other','OWNER','queued');

select is(atum.agent_home_failover_sweep(32)->>'created','0',
  'no move is created without a matching verified archive');

select set_config('c.checkpoint','36500000-0000-4000-8000-000000000020',true);
insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,
  agent_principal,generation,parent_generation,producing_home_epoch,expected_placement_revision,
  manifest_sha256,upload_verified,state,committed_at)
values(current_setting('c.checkpoint')::uuid,current_setting('c.home')::uuid,
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,3,2,1,1,
  repeat('e',64),true,'committed',clock_timestamp());
insert into atum_private.agent_home_checkpoint_archives(checkpoint_id,home_id,owner_principal,
  agent_principal,generation,storage_path,byte_size,root_version,archive_sha256,
  manifest_sha256,state)
values(current_setting('c.checkpoint')::uuid,current_setting('c.home')::uuid,
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,3,
  'agent-home/v2.1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/'
    ||current_setting('c.home')||'/generations/3/'||current_setting('c.checkpoint')
    ||'.36500000-0000-4000-8000-000000000021.sealed',300,1,repeat('f',64),repeat('e',64),'ready');
update atum_private.agent_home_placements set selected_generation=3,placement_revision=2,
  epoch_committed_at=clock_timestamp()-interval '20 minutes'
  where home_id=current_setting('c.home')::uuid;
update atum_private.cloud_agent_home set generation=3,parent_generation=2,
  manifest_key='v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/generations/3.manifest',
  manifest_sha256=repeat('e',64) where agent_principal=current_setting('f.agent')::uuid;

select is(atum.agent_home_failover_sweep(32)->>'observed','1',
  'default observe mode records the eligible would-be move');
select is((select action from atum_private.agent_home_failover_observations
    where home_id=current_setting('c.home')::uuid),'would_move',
  'observe mode writes a durable decision fact');
select is((select active_move_id::text from atum_private.agent_home_placements
    where home_id=current_setting('c.home')::uuid),null::text,
  'observe mode never creates the move');

update atum_private.agent_home_policies set failover_mode='on'
  where agent_principal=current_setting('f.agent')::uuid;
update atum_private.agent_home_readiness set last_ready_at_platform=clock_timestamp()-interval '14 minutes'
  where home_id=current_setting('c.home')::uuid and location_kind='cloud';
select is(atum.agent_home_failover_sweep(32)->>'created','0',
  'no move is created before the 15-minute delay');
update atum_private.agent_home_readiness set last_ready_at_platform=clock_timestamp()-interval '16 minutes'
  where home_id=current_setting('c.home')::uuid and location_kind='cloud';
select is(atum.agent_home_failover_sweep(32)->>'created','1',
  'the next sweep after 15 minutes creates one automatic failover');
select set_config('c.auto_move',(select active_move_id::text from atum_private.agent_home_placements
  where home_id=current_setting('c.home')::uuid),true);
select is((select intent||':'||status||':'||drain_result from atum_private.agent_home_moves
    where move_id=current_setting('c.auto_move')::uuid),
  'automatic_failover:ready_to_commit:unreachable',
  'automatic move selects the verified generation without a source drain');
select is(atum.agent_home_failover_sweep(32)->>'created','0',
  'an active move blocks every later sweep');
select is((select count(*)::text from atum_private.agent_home_moves
    where home_id=current_setting('c.home')::uuid and intent='automatic_failover'),'1',
  'the stable CAS creates one automatic move only');
select set_config('c.auto_import',atum.agent_home_archive_import_prepare(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  current_setting('c.auto_move')::uuid)::text,true);
select is(current_setting('c.auto_import')::jsonb#>>'{payload,portableArchiveSha256}',repeat('f',64),
  'unreachable-source import selects the verified periodic archive');
select is(current_setting('c.auto_import')::jsonb#>>'{payload,target,deviceServiceId}',
  current_setting('c.device'),'automatic import targets the next eligible destination without a source drain');

update atum_private.agent_home_connection_catalogs set home_epoch=2,
  active_move_id=current_setting('c.auto_move')::uuid
  where agent_principal=current_setting('f.agent')::uuid and device_service_id=current_setting('c.device')::uuid;
insert into atum_private.agent_home_feature_reports(owner_principal,agent_principal,location_kind,
  location_device_service_id,home_id,home_epoch,report_revision,loss_codes,
  unknown_export_class,conversation_override_count)
values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'cloud',null,
  current_setting('c.home')::uuid,1,1,array[]::text[],false,0);
select set_config('c.preflight',atum.agent_home_owner_preflight(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),
    'idempotencyKey',gen_random_uuid(),'agentPrincipal',current_setting('f.agent'),
    'target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('c.device')),
    'chosenModel',pg_temp.mac_choice(current_setting('c.device')::uuid),'catalogRevision',1,
    'expectedHomeEpoch',1,'expectedActiveMoveId',current_setting('c.auto_move')))::text,true);
select is(current_setting('c.preflight')::jsonb->>'outcome','ready',
  'manual override preflight remains available during uncommitted automation');
select set_config('c.manual_move','36500000-0000-4000-8000-000000000030',true);
select is(atum.agent_home_owner_move_request(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),
    'moveId',current_setting('c.manual_move'),'idempotencyKey',gen_random_uuid(),
    'agentPrincipal',current_setting('f.agent'),
    'target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('c.device')),
    'expectedHomeEpoch',1,'expectedActiveMoveId',current_setting('c.auto_move'),
    'acceptedPreflight',pg_temp.accepted(current_setting('c.preflight')::jsonb),
    'acceptCheckpointLoss',true))->>'state','finishing_current_work',
  'manual intent supersedes an uncommitted automatic move');
select is((select status from atum_private.agent_home_moves
    where move_id=current_setting('c.auto_move')::uuid),'superseded',
  'the automatic move is durably superseded');
select is((select active_move_id::text from atum_private.agent_home_placements
    where home_id=current_setting('c.home')::uuid),current_setting('c.manual_move'),
  'the manual move becomes the sole active move');

select * from finish();
rollback;
