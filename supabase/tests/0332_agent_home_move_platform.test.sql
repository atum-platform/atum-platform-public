-- Agent-home 0332: the 2.4 move-bound export fence and the Mac→cloud cloud_agent_home pointer.
-- The scenario is 0302's cloud participant pipeline plus these two fixes; it proves the
-- export fence without an operation is admitted (and refuses a wrong move/epoch/executor),
-- and a Mac→cloud commit advances cloud_agent_home + history only with the import receipt.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql
select atum.matrix_human_user_record(current_setting('f.owner')::uuid,'https://authority.test/',
  '01JDRVCMPNXQ7R8S9T0V2W3X4Y','@owner:authority.test');

create function pg_temp.err(p_sql text) returns text language plpgsql as $fn$
declare v_state text; v_message text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_message=message_text;
  return v_state||':'||v_message;
end $fn$;

create function pg_temp.owner_meta(p_request uuid) returns jsonb language sql as $fn$
  select jsonb_build_object('requestId',p_request,'surface','phone','authenticatedChannel','phone')
$fn$;

create function pg_temp.signed_meta(p_signer text,p_key text,p_device uuid,p_sequence bigint) returns jsonb
language sql as $fn$
  select jsonb_strip_nulls(jsonb_build_object('requestId',gen_random_uuid(),'commandId',gen_random_uuid(),
    'signer',p_signer,'signerKeyId',p_key,'deviceServiceId',p_device,'sequence',p_sequence,
    'issuedAt',floor(extract(epoch from clock_timestamp()-interval '1 second')*1000)::bigint,
    'expiresAt',floor(extract(epoch from clock_timestamp()+interval '1 hour')*1000)::bigint,
    'nonce',atum_private.b64u(extensions.gen_random_bytes(32)),'signature',repeat('B',86)))
$fn$;

create function pg_temp.fence(p_operation uuid) returns jsonb language sql as $fn$
  select jsonb_build_object('ownerUserId',(select matrix_user from atum_private.human_matrix_users
      where principal=current_setting('f.owner')::uuid),'agentPrincipal',current_setting('f.agent'),
    'homeId',current_setting('c.home'),'homeEpoch',(select home_epoch from atum_private.agent_home_placements
      where home_id=current_setting('c.home')::uuid),'executorTerm',e.executor_term,'leaseId',e.lease_id,
    'leaseExpiresAtPlatform',floor(extract(epoch from e.lease_expires)*1000)::bigint,
    'operation',jsonb_build_object('kind','job','id',p_operation))
  from atum_private.agent_home_current_executor(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) e
$fn$;

create function pg_temp.catalog(p_device uuid,p_epoch bigint,p_move uuid,p_client bigint,p_key text) returns jsonb
language sql as $fn$
  select jsonb_build_object('meta',pg_temp.signed_meta('mac_executor',
      (select identity_key_id from atum_private.device_services where device_service_id=p_device),p_device,100+p_client),
    'publishId',gen_random_uuid(),'idempotencyKey',gen_random_uuid(),'deviceServiceId',p_device,
    'ownerUserId',(select matrix_user from atum_private.human_matrix_users where principal=current_setting('f.owner')::uuid),
    'agentPrincipal',current_setting('f.agent'),
    'homeId',current_setting('c.home'),'homeEpoch',p_epoch,'activeMoveId',p_move,
    'clientCatalogRevision',p_client,'contentSha256',repeat('d',64),
    'generatedAtPlatformEstimate',floor(extract(epoch from clock_timestamp())*1000)::bigint,
    'freshUntilPlatform',floor(extract(epoch from clock_timestamp()+interval '5 minutes')*1000)::bigint,
    'connections',jsonb_build_array(jsonb_build_object('connectionRef','conn_codexplan00000001',
      'source','chatgpt_plan','providerLabel','ChatGPT','state','available','models',jsonb_build_array(
        jsonb_build_object('model','gpt-5.6-luna','modelLabel','GPT-5.6 Luna',
          'efforts',jsonb_build_array('low','medium','high','max'),'defaultEffort','medium')))))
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
    'chosenModel',p_preflight#>'{common,chosenModel}','featureLosses',p_preflight#>'{common,featureLosses}',
    'lastCheckpointAtPlatform',p_preflight#>'{common,lastCheckpointAtPlatform}',
    'conversationOverrideCount',(p_preflight#>>'{common,conversationOverrideCount}')::integer,
    'checkpointLoss',p_preflight#>'{common,checkpointLoss}')
$fn$;

-- Give the cloud source an actual committed HomeStore generation before the
-- portable placement is materialized. This proves bootstrap binds generation 7,
-- not synthetic genesis 1.
insert into atum_private.cloud_agent_home(agent_principal,owner_principal,generation,manifest_key,
  manifest_sha256,size_bytes,image_digest,config_digest,quiesced,parent_generation,
  committed_lease_generation,committed_invocation,committed_at)
values(current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,7,
  'v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/generations/7.manifest',
  repeat('7',64),700,'sha256:'||repeat('1',64),'sha256:'||repeat('2',64),true,6,1,null,clock_timestamp());

-- The current controller advertises the required 2.4+ capability. The stale
-- lease token remains capability evidence after a Mac commit, never execution authority.
update atum_private.cloud_runtime_revisions set capabilities=capabilities||'"atum.agent-home/2.4"'::jsonb
  where revision='64d4840438';
update atum_private.cloud_file_lease_attestations set capabilities=capabilities||'"atum.agent-home/2.4"'::jsonb
  where agent=current_setting('f.agent')::uuid;
update atum_private.cloud_dispatch_policy set aliases='["default","nguyet-thuc"]'::jsonb where singleton;

select set_config('c.controller_key',(select atum_private.key_id(public_key) from (
  select decode('302a300506032b6570032100'||repeat('55',32),'hex') public_key) k),true);
insert into atum_private.cloud_controller_signing_keys(key_id,controller,public_key,state)
values(current_setting('c.controller_key'),'16100000-0000-4000-8000-000000000001',
  decode('302a300506032b6570032100'||repeat('55',32),'hex'),'active');

select set_config('c.device','30210000-0000-4000-8000-000000000001',true);
select set_config('c.local_executor','30210000-0000-4000-8000-000000000002',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
values(current_setting('c.device')::uuid,current_setting('f.owner')::uuid,'Mac mini','26.7.0',
  decode(repeat('61',91),'hex'),atum_private.key_id(decode(repeat('61',91),'hex')),
  decode(repeat('62',91),'hex'),atum_private.key_id(decode(repeat('62',91),'hex')),
  (select matrix_user from atum_private.human_matrix_users where principal=current_setting('f.owner')::uuid),
  'CLOUD-MOVE-MAC','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',
  1,array['terminal','computer'],array[current_setting('c.controller_key')],'active');
insert into atum.matrix_executors(id,owner,agent,kind,device,host_device,session_id,operation_id,state,expires_at)
values(current_setting('c.local_executor')::uuid,current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  'local','CLOUD-MOVE-MAC','CLOUD-MOVE-MAC','CloudMoveMacSession',gen_random_uuid(),'active',
  clock_timestamp()+interval '2 hours');

select set_config('c.home',atum.matrix_agent_home_read(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid)->>'homeId',true);
select is((select selected_generation::text from atum_private.agent_home_placements
    where home_id=current_setting('c.home')::uuid),'7',
  'cloud placement bootstraps from the exact committed HomeStore generation');
select is(atum.agent_home_cloud_participant_context('16100000-0000-4000-8000-000000000001',
    repeat('c',64),current_setting('f.executor')::uuid)->>'agentPrincipal',current_setting('f.agent'),
  'every controller route reauthenticates the active trusted live cloud participant');
update atum.matrix_executors set expires_at=clock_timestamp()-interval '1 second'
  where id=current_setting('f.executor')::uuid;
select is(pg_temp.err(format($q$select atum.agent_home_cloud_participant_context(
    '16100000-0000-4000-8000-000000000001',repeat('c',64),%L::uuid)$q$,current_setting('f.executor'))),
  '42501:matrix_denied','an expired cloud executor cannot use unsigned participant routes');
update atum.matrix_executors set expires_at=clock_timestamp()+interval '2 hours'
  where id=current_setting('f.executor')::uuid;

select is(atum.agent_home_catalog_ingest(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  pg_temp.catalog(current_setting('c.device')::uuid,1,null,1,current_setting('c.controller_key')),true)->>'outcome',
  'accepted','a custody-bound target Mac publishes its first pre-move catalog');
select is(atum.agent_home_feature_report(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.signed_meta('cloud_workload',current_setting('c.controller_key'),
      current_setting('f.executor')::uuid,40),'homeId',current_setting('c.home'),'homeEpoch',1,
    'reportRevision',1,'lossCodes',jsonb_build_array('cloud_computer','push_delivery'),
    'unknownExportClass',true,'conversationOverrideCount',2),true)->>'outcome','accepted',
  'cloud participant reports client-known losses and override count');
select is(atum.agent_home_owner_preflight(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),'idempotencyKey',gen_random_uuid(),
    'agentPrincipal',current_setting('f.agent'),'target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('c.device')),
    'chosenModel',pg_temp.mac_choice(current_setting('c.device')::uuid),'catalogRevision',2,
    'expectedHomeEpoch',1,'expectedActiveMoveId',null))->>'reason','unknown_export_class',
  'unknown client export classes block preflight');
select is(atum.agent_home_feature_report(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.signed_meta('cloud_workload',current_setting('c.controller_key'),
      current_setting('f.executor')::uuid,41),'homeId',current_setting('c.home'),'homeEpoch',1,
    'reportRevision',2,'lossCodes',jsonb_build_array('cloud_computer','push_delivery'),
    'unknownExportClass',false,'conversationOverrideCount',2),true)->>'outcome','accepted',
  'resolved export inventory unblocks admission');

select set_config('c.preflight',atum.agent_home_owner_preflight(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),
    'idempotencyKey',gen_random_uuid(),'agentPrincipal',current_setting('f.agent'),
    'target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('c.device')),
    'chosenModel',pg_temp.mac_choice(current_setting('c.device')::uuid),'catalogRevision',2,
    'expectedHomeEpoch',1,'expectedActiveMoveId',null))::text,true);
select is(current_setting('c.preflight')::jsonb->>'outcome','ready','cloud-to-Mac preflight is ready');
select ok(current_setting('c.preflight')::jsonb#>'{common,featureLosses}'
    @> '["cloud_computer","conversation_overrides_cleared","drive_publication","push_delivery"]'::jsonb,
  'cloud-to-Mac preflight merges platform- and client-known actual losses');

select set_config('c.move','30210000-0000-4000-8000-000000000010',true);
select set_config('c.move_key','30210000-0000-4000-8000-000000000011',true);
select set_config('c.requested',atum.agent_home_owner_move_request(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),'moveId',current_setting('c.move'),
    'idempotencyKey',current_setting('c.move_key'),'agentPrincipal',current_setting('f.agent'),
    'target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('c.device')),
    'expectedHomeEpoch',1,'expectedActiveMoveId',null,'acceptedPreflight',pg_temp.accepted(current_setting('c.preflight')::jsonb),
    'acceptCheckpointLoss',false))::text,true);
select is(current_setting('c.requested')::jsonb->>'state','finishing_current_work','cloud source move is admitted');
select is(atum.agent_home_catalog_ingest(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  pg_temp.catalog(current_setting('c.device')::uuid,2,current_setting('c.move')::uuid,1,current_setting('c.controller_key')),true)
  ->>'outcome','accepted','only the target republishes catalog N+1/moveId');
-- Restart replay: the platform stores one meta-seed set per move (the dispatch row keeps it, and
-- refreshes it only after 110 minutes), so a re-signed message after a restart carries the same
-- request ids and the same bytes. Capture it in the requested phase and compare it after the
-- checkpoint moved the move to ready_to_commit.
select set_config('c.feed_meta',(atum.agent_home_cloud_move_feed(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,null)
  ->'observations'->0->'meta')::text,true);
select ok(current_setting('c.feed_meta')::jsonb ? 'drain' and current_setting('c.feed_meta')::jsonb ? 'receipt',
  'the feed serves the move meta seeds it will re-serve after a restart');

select set_config('c.cloud_fence',pg_temp.fence(current_setting('c.move')::uuid)::text,true);
select is(atum.agent_home_move_drain_ack(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('moveId',current_setting('c.move'),'result','quiesced','fence',current_setting('c.cloud_fence')::jsonb,
    'replay',pg_temp.signed_meta('cloud_workload',current_setting('c.controller_key'),current_setting('f.executor')::uuid,1)
      -'requestId'-'signer'-'signerKeyId'-'deviceServiceId'-'signature',
    'signerKeyId',current_setting('c.controller_key'),'signatureValid',true))->>'outcome','draining',
  'cloud source sends the required drain acknowledgement');

select set_config('c.checkpoint','30210000-0000-4000-8000-000000000012',true);
select set_config('c.capture',jsonb_build_object(
  'meta',pg_temp.signed_meta('cloud_workload',current_setting('c.controller_key'),current_setting('f.executor')::uuid,2),
  'fence',current_setting('c.cloud_fence')::jsonb,'expectedPlacementRevision',1,
  'generation',8,'parentGeneration',7,'dirty',true,'reason','move_drain','manifestSha256',repeat('8',64),
  'includedFiles',3,'skipped',jsonb_build_array(),'consistency',jsonb_build_object(
    'writersQuiesced',true,'sqliteMethod','sqlite_backup','stableFilesStaged',true))::text,true);
select set_config('c.home_ref',jsonb_build_object('generation',8,
  'manifestKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/generations/8.manifest',
  'manifestSha256',repeat('8',64),'sizeBytes',800,'imageDigest','sha256:'||repeat('1',64),
  'configDigest','sha256:'||repeat('2',64),'quiesced',true)::text,true);
select is(atum.agent_home_cloud_checkpoint_commit(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  current_setting('c.checkpoint')::uuid,current_setting('c.capture')::jsonb,current_setting('c.home_ref')::jsonb,true)
  ->>'outcome','committed','cloud checkpoint commits through the cloud lane');
select is((select status from atum_private.agent_home_moves where move_id=current_setting('c.move')::uuid),
  'ready_to_commit','cloud source reaches ready-to-commit only through drain plus checkpoint');
select is((atum.agent_home_cloud_move_feed(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,null)
  ->'observations'->0->'meta')::text,current_setting('c.feed_meta'),
  'feed meta seeds stay byte-identical after the move changes phase');

select set_config('c.lineage',jsonb_build_object('ownerUserId',(select matrix_user from atum_private.human_matrix_users
    where principal=current_setting('f.owner')::uuid),
  'agentPrincipal',current_setting('f.agent'),'homeId',current_setting('c.home'),'source',jsonb_build_object('kind','cloud'),
  'homeEpoch',1,'placementRevision',2,'generation',8,'parentGeneration',7,'manifestSha256',repeat('8',64))::text,true);
-- The 2.4 controller signs the executor lease fence and never the drain operation.
-- A fence with no operation binds the move's recorded drain operation.
select set_config('c.export_fence',(pg_temp.fence(current_setting('c.move')::uuid)-'operation')::text,true);
select is(pg_temp.err(format($q$select atum.agent_home_cloud_export_admit(
    current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object('meta',pg_temp.signed_meta('cloud_workload',current_setting('c.controller_key'),
        current_setting('f.executor')::uuid,3),
      'fence',current_setting('c.export_fence')::jsonb,'moveId',gen_random_uuid(),
      'expectedActiveMoveId',current_setting('c.move'),'lineage',current_setting('c.lineage')::jsonb,
      'exportAdapter','cloud_home_store_v1','sourceArchiveSha256',repeat('a',64),
      'sourceSealing','controller_workload_key_custody','workloadKeysExposed',false),true)$q$)),
  'PT409:agent_home_stale_cas','export refuses a move id that is not this placement''s active move');
select is(atum.agent_home_cloud_export_admit(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.signed_meta('cloud_workload',current_setting('c.controller_key'),current_setting('f.executor')::uuid,3),
    'fence',jsonb_set(current_setting('c.export_fence')::jsonb,'{homeEpoch}',to_jsonb(2)),'moveId',current_setting('c.move'),
    'expectedActiveMoveId',current_setting('c.move'),'lineage',current_setting('c.lineage')::jsonb,
    'exportAdapter','cloud_home_store_v1','sourceArchiveSha256',repeat('a',64),
    'sourceSealing','controller_workload_key_custody','workloadKeysExposed',false),true)#>>'{refusal,reason}',
  'stale_home_epoch','export refuses a fence from another home epoch');
select is(atum.agent_home_cloud_export_admit(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.signed_meta('cloud_workload',current_setting('c.controller_key'),current_setting('f.executor')::uuid,3),
    'fence',jsonb_set(current_setting('c.export_fence')::jsonb,'{executorTerm}',
      to_jsonb((current_setting('c.export_fence')::jsonb->>'executorTerm')::bigint+1)),'moveId',current_setting('c.move'),
    'expectedActiveMoveId',current_setting('c.move'),'lineage',current_setting('c.lineage')::jsonb,
    'exportAdapter','cloud_home_store_v1','sourceArchiveSha256',repeat('a',64),
    'sourceSealing','controller_workload_key_custody','workloadKeysExposed',false),true)#>>'{refusal,reason}',
  'stale_executor_term','export refuses another executor term');
select is(atum.agent_home_cloud_export_admit(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.signed_meta('cloud_workload',current_setting('c.controller_key'),current_setting('f.executor')::uuid,3),
    'fence',jsonb_set(current_setting('c.export_fence')::jsonb,'{leaseId}',to_jsonb(gen_random_uuid())),'moveId',current_setting('c.move'),
    'expectedActiveMoveId',current_setting('c.move'),'lineage',current_setting('c.lineage')::jsonb,
    'exportAdapter','cloud_home_store_v1','sourceArchiveSha256',repeat('a',64),
    'sourceSealing','controller_workload_key_custody','workloadKeysExposed',false),true)#>>'{refusal,reason}',
  'wrong_lease','export refuses another executor''s lease');
update atum_private.agent_home_moves set drain_operation_kind=null,drain_operation_id=null
  where move_id=current_setting('c.move')::uuid;
select is(atum.agent_home_cloud_export_admit(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.signed_meta('cloud_workload',current_setting('c.controller_key'),current_setting('f.executor')::uuid,3),
    'fence',current_setting('c.export_fence')::jsonb,'moveId',current_setting('c.move'),
    'expectedActiveMoveId',current_setting('c.move'),'lineage',current_setting('c.lineage')::jsonb,
    'exportAdapter','cloud_home_store_v1','sourceArchiveSha256',repeat('a',64),
    'sourceSealing','controller_workload_key_custody','workloadKeysExposed',false),true)#>>'{refusal,reason}',
  'wrong_operation','a move with no recorded drain operation cannot bind an export fence');
update atum_private.agent_home_moves set drain_operation_kind='job',
  drain_operation_id=current_setting('c.move')::uuid where move_id=current_setting('c.move')::uuid;
select is(atum.agent_home_cloud_export_admit(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.signed_meta('cloud_workload',current_setting('c.controller_key'),current_setting('f.executor')::uuid,3),
    'fence',current_setting('c.export_fence')::jsonb,'moveId',current_setting('c.move'),
    'expectedActiveMoveId',current_setting('c.move'),'lineage',current_setting('c.lineage')::jsonb,
    'exportAdapter','cloud_home_store_v1','sourceArchiveSha256',repeat('a',64),
    'sourceSealing','controller_workload_key_custody','workloadKeysExposed',false),true)#>>'{payload,outcome}',
  'exported','the 2.4 move-bound executor fence exports without an operation');
select is(atum.agent_home_archive_conversion_admit(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.signed_meta('platform_controller',current_setting('c.controller_key'),null,4),
    'moveId',current_setting('c.move'),'lineage',current_setting('c.lineage')::jsonb,
    'conversionAdapter','trusted_controller_portable_archive_v1','sourceArchiveSha256',repeat('a',64),
    'portableArchiveSha256',repeat('b',64),'portableManifestSha256',repeat('8',64),
    'outputSealing','owner_agent_home','workloadKeysExposed',false,'verified',true),true)#>>'{payload,outcome}',
  'converted','trusted conversion is receipted');

select set_config('c.upload',atum.agent_home_cloud_archive_upload_begin(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,current_setting('c.move')::uuid,8,800)::text,true);
select is(atum.agent_home_cloud_archive_upload_complete(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  current_setting('c.move')::uuid,8,(current_setting('c.upload')::jsonb->>'uploadToken')::uuid,800,repeat('b',64))
  ->>'outcome','stored','converted portable archive enters platform custody');

select set_config('c.import',jsonb_build_object('meta',
    pg_temp.signed_meta('platform_controller',current_setting('c.controller_key'),null,5),
  'moveId',current_setting('c.move'),'lineage',current_setting('c.lineage')::jsonb,
  'target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('c.device')),
  'importAdapter','portable_home_import_v1','portableArchiveSha256',repeat('b',64),
  'portableManifestSha256',repeat('8',64),'outputSealing','owner_agent_home',
  'credentialMaterialIncluded',false)::text,true);
select is(atum.agent_home_archive_import_stage(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  current_setting('c.import')::jsonb,true)->>'outcome','staged','Mac import instruction is staged');
select is(atum.agent_home_archive_import_receipt_admit(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.signed_meta('mac_executor',(select identity_key_id from atum_private.device_services
      where device_service_id=current_setting('c.device')::uuid),current_setting('c.device')::uuid,6),
    'moveId',current_setting('c.move'),'target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('c.device')),
    'lineage',current_setting('c.lineage')::jsonb,'portableArchiveSha256',repeat('b',64),
    'portableManifestSha256',repeat('8',64),'outcome','imported','reason',null),true,
    current_setting('c.device')::uuid)->>'outcome','imported','Mac target import receipt is admitted');

-- Defense in depth: the Mac receipt admitted above is bound to the staged import, but the commit
-- re-checks the full lineage against the placement and the committed source checkpoint. A stored
-- receipt naming another generation refuses before any placement mutation.
update atum_private.agent_home_archive_pipeline_messages
  set message=jsonb_set(message,'{lineage,generation}',to_jsonb(9))
  where move_id=current_setting('c.move')::uuid and kind='import_receipt';
select set_config('c.commit_bad_receipt',atum.agent_home_cloud_move_commit(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,jsonb_build_object('moveId',current_setting('c.move'),
    'idempotencyKey',current_setting('c.move_key'),'expectedHomeEpoch',1,'expectedPlacementRevision',2))::text,true);
select is(current_setting('c.commit_bad_receipt')::jsonb#>>'{refusal,reason}','archive_import_required',
  'a cloud-to-Mac commit refuses an import receipt whose lineage is not the committed checkpoint');
select is((select location_kind from atum_private.agent_home_placements where home_id=current_setting('c.home')::uuid),
  'cloud','the refused cloud-to-Mac commit leaves the cloud home authoritative');
update atum_private.agent_home_archive_pipeline_messages
  set message=jsonb_set(message,'{lineage,generation}',to_jsonb(8))
  where move_id=current_setting('c.move')::uuid and kind='import_receipt';

-- Expire catalog wall-clock freshness after admission. Exact revision/epoch
-- binding still commits this long move.
update atum_private.agent_home_connection_catalogs set effective_fresh_until_platform=clock_timestamp()-interval '1 second'
  where agent_principal=current_setting('f.agent')::uuid and device_service_id=current_setting('c.device')::uuid;
select set_config('c.commit',atum.agent_home_cloud_move_commit(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('moveId',current_setting('c.move'),'idempotencyKey',current_setting('c.move_key'),
    'expectedHomeEpoch',1,'expectedPlacementRevision',2))::text,true);
select is(current_setting('c.commit')::jsonb#>>'{payload,outcome}','committed',
  'cloud-to-Mac commits after the complete archive pipeline despite elapsed catalog freshness');
select is((select location_kind from atum_private.agent_home_placements where home_id=current_setting('c.home')::uuid),
  'mac','Mac is the sole committed home');
select is((select count(*)::text from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid
    and executor=current_setting('f.executor')::uuid),'0','commit withdraws the stale cloud lease');

select is(atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
    'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,
    'readiness',jsonb_build_object('runtimeRevision','64d4840438',
      'capabilities','["browser","files","models","shell","atum.agent-home/2.4"]'::jsonb,'definitionRevision',7)))
  ->>'reason','not_preferred','offline Mac home never silently falls back to a paid cloud lease');
select is(pg_temp.err(format($q$select atum_private.matrix_execution_policy_invocation_guard(%L::uuid,
  jsonb_build_object('operation','claim','executorId',%L),true)$q$,current_setting('f.owner'),current_setting('f.executor'))),
  'P0001:matrix_denied','cloud cannot claim or answer while the Mac is the committed home');

-- Reverse move: the Mac acquires its exact-home lease, drains, uploads and
-- commits generation 9; the cloud target imports that archive and becomes home.
select set_config('c.local_lease',atum.matrix_executor_lease(current_setting('f.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('c.local_executor'),'protocol',2))::text,true);
select is(current_setting('c.local_lease')::jsonb->>'held','true','committed Mac home acquires its exact lease');
select is(atum.agent_home_catalog_ingest(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  pg_temp.catalog(current_setting('c.device')::uuid,2,null,2,current_setting('c.controller_key')),true)->>'outcome',
  'accepted','Mac source republishes N/null after commit');
insert into atum_private.agent_home_readiness(home_id,location_kind,location_device_service_id,home_epoch,
  received_at_platform,reported_at_local_ms,last_ready_at_platform,reachable,power_state,
  home_accessible,runtime_usable,matrix_intake_working)
select current_setting('c.home')::uuid,'mac',current_setting('c.device')::uuid,2,observed,
  floor(extract(epoch from observed)*1000)::bigint,null,false,'unknown',false,false,false
from (select clock_timestamp() observed) time;
select set_config('c.force_preflight',atum.agent_home_owner_preflight(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),
    'idempotencyKey',gen_random_uuid(),'agentPrincipal',current_setting('f.agent'),
    'target',jsonb_build_object('kind','cloud'),'chosenModel',jsonb_build_object('destination','cloud','source','atum',
      'connectionRef','conn_atummanaged000001','model','nguyet-thuc','effort','medium'),
    'catalogRevision',0,'expectedHomeEpoch',2,'expectedActiveMoveId',null))::text,true);
select ok(current_setting('c.force_preflight')::jsonb#>'{common,featureLosses}'
    @> '["changes_since_last_checkpoint_lost"]'::jsonb,
  'offline Mac preflight discloses checkpoint loss');
select set_config('c.force_move','30210000-0000-4000-8000-000000000018',true);
select set_config('c.force_key','30210000-0000-4000-8000-000000000019',true);
select is(atum.agent_home_owner_move_request(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),'moveId',current_setting('c.force_move'),
    'idempotencyKey',current_setting('c.force_key'),'agentPrincipal',current_setting('f.agent'),
    'target',jsonb_build_object('kind','cloud'),'expectedHomeEpoch',2,'expectedActiveMoveId',null,
    'acceptedPreflight',pg_temp.accepted(current_setting('c.force_preflight')::jsonb),'acceptCheckpointLoss',true))
  ->>'state','finishing_current_work','owner acceptance admits the explicit forced move');
select is(atum.agent_home_owner_move_progress(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  current_setting('c.force_move')::uuid)->>'state','moving',
  'accepted unreachable source uses the last verified checkpoint without a status fixture');
select is((select owner_forced_unreachable::text from atum_private.agent_home_moves
    where move_id=current_setting('c.force_move')::uuid),'true','source_unreachable_forced is produced');
select is(atum.agent_home_owner_move_cancel(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),'cancelId',gen_random_uuid(),
    'idempotencyKey',gen_random_uuid(),'agentPrincipal',current_setting('f.agent'),
    'moveId',current_setting('c.force_move'),'expectedHomeEpoch',2,
    'expectedActiveMoveId',current_setting('c.force_move')))->>'reason','owner_cancelled',
  'owner abort resumes the Mac before forced commit');
insert into atum_private.agent_home_readiness(home_id,location_kind,location_device_service_id,home_epoch,
  received_at_platform,reported_at_local_ms,last_ready_at_platform,reachable,power_state,
  home_accessible,runtime_usable,matrix_intake_working)
select current_setting('c.home')::uuid,'mac',current_setting('c.device')::uuid,2,observed,
  floor(extract(epoch from observed)*1000)::bigint,observed,true,'awake',true,true,true
from (select clock_timestamp() observed) time
on conflict(home_id,location_kind,coalesce(location_device_service_id,'00000000-0000-0000-0000-000000000000'::uuid))
do update set received_at_platform=excluded.received_at_platform,reported_at_local_ms=excluded.reported_at_local_ms,
  last_ready_at_platform=excluded.last_ready_at_platform,reachable=true,power_state='awake',
  home_accessible=true,runtime_usable=true,matrix_intake_working=true;
select set_config('c.preflight2',atum.agent_home_owner_preflight(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),
    'idempotencyKey',gen_random_uuid(),'agentPrincipal',current_setting('f.agent'),
    'target',jsonb_build_object('kind','cloud'),'chosenModel',jsonb_build_object('destination','cloud','source','atum',
      'connectionRef','conn_atummanaged000001','model','nguyet-thuc','effort','medium'),
    'catalogRevision',0,'expectedHomeEpoch',2,'expectedActiveMoveId',null))::text,true);
select is(current_setting('c.preflight2')::jsonb->>'outcome','ready','Mac-to-cloud preflight is ready');
-- A Mac home with no cloud pointer row would drain the Mac for a move whose commit must refuse
-- (`cloud_pointer_missing`). Refuse at request time instead; the Mac never stops.
create temporary table move2_cloud_pointer as
  select * from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid;
delete from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid;
select is(atum.agent_home_owner_move_request(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),'moveId',gen_random_uuid(),
    'idempotencyKey',gen_random_uuid(),'agentPrincipal',current_setting('f.agent'),
    'target',jsonb_build_object('kind','cloud'),'expectedHomeEpoch',2,'expectedActiveMoveId',null,
    'acceptedPreflight',pg_temp.accepted(current_setting('c.preflight2')::jsonb),'acceptCheckpointLoss',false))
  ->>'reason','cloud_pointer_missing','a Mac-to-cloud request without a cloud pointer is refused before the Mac drains');
select is((select active_move_id::text from atum_private.agent_home_placements
    where home_id=current_setting('c.home')::uuid),null::text,
  'the refused request never becomes the active move');
insert into atum_private.cloud_agent_home select * from move2_cloud_pointer;
select set_config('c.move2','30210000-0000-4000-8000-000000000020',true);
select set_config('c.move_key2','30210000-0000-4000-8000-000000000021',true);
select set_config('c.requested2',atum.agent_home_owner_move_request(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),'moveId',current_setting('c.move2'),
    'idempotencyKey',current_setting('c.move_key2'),'agentPrincipal',current_setting('f.agent'),
    'target',jsonb_build_object('kind','cloud'),'expectedHomeEpoch',2,'expectedActiveMoveId',null,
    'acceptedPreflight',pg_temp.accepted(current_setting('c.preflight2')::jsonb),'acceptCheckpointLoss',false))::text,true);
select is(current_setting('c.requested2')::jsonb->>'state','finishing_current_work','Mac source move is admitted');
select is((select active_move_id::text from atum_private.agent_home_placements
  where home_id=current_setting('c.home')::uuid),current_setting('c.move2'),
  'Mac source move is the active move before drain');
select is(jsonb_array_length(atum.agent_home_cloud_move_feed(
    '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,'c0')->'observations')::text,
  '0','cloud target feed waits for the Mac source checkpoint');

select set_config('c.mac_fence',pg_temp.fence(current_setting('c.move2')::uuid)::text,true);
select is(atum.agent_home_move_drain_ack(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('moveId',current_setting('c.move2'),'result','quiesced','fence',current_setting('c.mac_fence')::jsonb,
    'replay',pg_temp.signed_meta('mac_executor',(select identity_key_id from atum_private.device_services
      where device_service_id=current_setting('c.device')::uuid),current_setting('c.device')::uuid,20)
      -'requestId'-'signer'-'signerKeyId'-'deviceServiceId'-'signature',
    'signerKeyId',(select identity_key_id from atum_private.device_services where device_service_id=current_setting('c.device')::uuid),
    'signatureValid',true))->>'outcome','draining','Mac source drain is acknowledged');
select set_config('c.checkpoint2','30210000-0000-4000-8000-000000000022',true);
select is(atum.agent_home_checkpoint_reserve(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('checkpointId',current_setting('c.checkpoint2'),'expectedPlacementRevision',3,
    'fence',current_setting('c.mac_fence')::jsonb,'replay',pg_temp.signed_meta('mac_executor',
      (select identity_key_id from atum_private.device_services where device_service_id=current_setting('c.device')::uuid),
      current_setting('c.device')::uuid,21)-'requestId'-'signer'-'signerKeyId'-'deviceServiceId'-'signature',
    'signerKeyId',(select identity_key_id from atum_private.device_services where device_service_id=current_setting('c.device')::uuid),
    'signatureValid',true))->>'outcome','reserved','Mac source reserves the next generation');
select set_config('c.upload2',atum.agent_home_checkpoint_archive_upload_begin(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,current_setting('c.device')::uuid,9,current_setting('c.checkpoint2')::uuid,900)::text,true);
select is(atum.agent_home_checkpoint_archive_upload_complete(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  current_setting('c.device')::uuid,9,current_setting('c.checkpoint2')::uuid,
  (current_setting('c.upload2')::jsonb->>'uploadToken')::uuid,900,repeat('9',64))->>'outcome','stored',
  'Mac portable archive enters custody');
select is(atum.agent_home_checkpoint_commit(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('checkpointId',current_setting('c.checkpoint2'),'generation',9,'parentGeneration',8,
    'expectedHomeEpoch',2,'expectedPlacementRevision',3,'manifestSha256',repeat('9',64),'uploadVerified',true,
    'fence',current_setting('c.mac_fence')::jsonb,'replay',pg_temp.signed_meta('mac_executor',
      (select identity_key_id from atum_private.device_services where device_service_id=current_setting('c.device')::uuid),
      current_setting('c.device')::uuid,22)-'requestId'-'signer'-'signerKeyId'-'deviceServiceId'-'signature',
    'signerKeyId',(select identity_key_id from atum_private.device_services where device_service_id=current_setting('c.device')::uuid),
    'signatureValid',true))->>'outcome','committed','Mac checkpoint commits');
select is((select status from atum_private.agent_home_moves where move_id=current_setting('c.move2')::uuid),
  'ready_to_commit','cloud target reaches ready-to-commit only through drain plus checkpoint');
select is(jsonb_array_length(atum.agent_home_cloud_move_feed(
    '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,'c0')->'observations')::text,
  '1','cloud target feed dispatches only after the portable generation is committed');

select set_config('c.prepared',atum.agent_home_archive_import_prepare(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,current_setting('c.move2')::uuid)::text,true);
select set_config('c.import2',((current_setting('c.prepared')::jsonb->'payload')||jsonb_build_object('meta',
  (current_setting('c.prepared')::jsonb->'signing')||jsonb_build_object('signer','platform_controller',
    'signerKeyId',current_setting('c.controller_key'),'signature',repeat('B',86))))::text,true);
select is(atum.agent_home_archive_import_store(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  current_setting('c.import2')::jsonb,true)->>'moveId',current_setting('c.move2'),'cloud import instruction is stored');
-- Without the cloud-signed receipt the commit refuses and leaves both the Mac authority
-- and the old cloud pointer untouched.
select set_config('c.commit_without_receipt',atum.agent_home_cloud_move_commit(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,jsonb_build_object('moveId',current_setting('c.move2'),
    'idempotencyKey',current_setting('c.move_key2'),'expectedHomeEpoch',2,'expectedPlacementRevision',4))::text,true);
select is(current_setting('c.commit_without_receipt')::jsonb#>>'{refusal,reason}','archive_import_required',
  'Mac-to-cloud refuses the commit when the import receipt is missing');
select is((select location_kind from atum_private.agent_home_placements where home_id=current_setting('c.home')::uuid),
  'mac','the refused commit leaves the Mac home authoritative');
select is((select generation||':'||manifest_sha256 from atum_private.cloud_agent_home
    where agent_principal=current_setting('f.agent')::uuid),'8:'||repeat('8',64),
  'the refused commit leaves the old cloud pointer untouched');
select is(atum.agent_home_archive_import_receipt_admit(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.signed_meta('cloud_workload',current_setting('c.controller_key'),
      current_setting('f.executor')::uuid,23),'moveId',current_setting('c.move2'),'target',jsonb_build_object('kind','cloud'),
    'lineage',current_setting('c.import2')::jsonb->'lineage',
    'portableArchiveSha256',current_setting('c.import2')::jsonb->>'portableArchiveSha256',
    'portableManifestSha256',current_setting('c.import2')::jsonb->>'portableManifestSha256',
    'outcome','imported','reason',null),true,null)->>'outcome','imported','cloud target import receipt is admitted');
select set_config('c.commit2',atum.agent_home_cloud_move_commit(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('moveId',current_setting('c.move2'),'idempotencyKey',current_setting('c.move_key2'),
    'expectedHomeEpoch',2,'expectedPlacementRevision',4))::text,true);
select is(current_setting('c.commit2')::jsonb#>>'{payload,outcome}','committed','Mac-to-cloud commits the complete pipeline');
select is((select generation||':'||parent_generation||':'||manifest_key||':'||manifest_sha256||':'||quiesced::text
    from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),
  '9:8:v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/generations/9.manifest:'||repeat('9',64)||':true',
  'Mac-to-cloud commit advances the cloud pointer to the imported generation and manifest');
select is((select image_digest||':'||config_digest||':'||size_bytes from atum_private.cloud_agent_home
    where agent_principal=current_setting('f.agent')::uuid),
  'sha256:'||repeat('1',64)||':sha256:'||repeat('2',64)||':800',
  'the imported generation keeps the cloud runtime digests and byte size');
select is((select string_agg(generation::text,',' order by generation) from atum_private.cloud_agent_home_history
    where agent_principal=current_setting('f.agent')::uuid),'7,8',
  'the commit records the outgoing cloud generations 7 and 8 in history');
select is((select location_kind from atum_private.agent_home_placements where home_id=current_setting('c.home')::uuid),
  'cloud','cloud becomes the sole committed home');
select set_config('c.cloud_lease2',atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',
  jsonb_build_object('operation','acquire','executorId',current_setting('f.executor'),'protocol',3,
    'readiness',jsonb_build_object('runtimeRevision','64d4840438',
      'capabilities','["browser","files","models","shell","atum.agent-home/2.4"]'::jsonb,
      'definitionRevision',7)))::text,true);
select is(current_setting('c.cloud_lease2')::jsonb->>'held','true','committed cloud home acquires its exact lease');
select set_config('c.ready_fence',(pg_temp.fence(current_setting('c.move2')::uuid)-'operation')::text,true);
select is(atum.agent_home_readiness_report(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('fence',current_setting('c.ready_fence')::jsonb,
    'reportedAtLocal',floor(extract(epoch from clock_timestamp())*1000)::bigint,'powerState','awake',
    'checks',jsonb_build_object('homeAccessible',true,'runtimeUsable',true,'matrixIntakeWorking',true),
    'replay',pg_temp.signed_meta('cloud_workload',current_setting('c.controller_key'),
      current_setting('f.executor')::uuid,24)-'requestId'-'signer'-'signerKeyId'-'deviceServiceId'-'signature',
    'signerKeyId',current_setting('c.controller_key'),'signatureValid',true))->>'reachable','true',
  'cloud readiness is admitted with the controller key');
select is(atum.agent_home_owner_move_progress(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  current_setting('c.move2')::uuid)->>'state','ready','cloud readiness INSERT projects ready progress');
select ok((atum.agent_home_owner_move_progress(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  current_setting('c.move2')::uuid)->>'sequence')::bigint>1,'cloud readiness INSERT bumps progress sequence');

select * from finish();
rollback;
