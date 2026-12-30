-- Agent-home 2.5 S1: MAS-owner authority, optional device signing, sanitized catalogs and current-home model choice.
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

select has_table('atum_private','agent_home_owner_preflights','0302 creates private owner preflight replay state');
select has_table('atum_private','agent_home_connection_catalogs','0302 creates sanitized catalog state');
select has_table('atum_private','agent_home_model_connection_refs','0302 creates opaque model connection refs');
select is((select count(*)::text from information_schema.role_table_grants where table_schema='atum_private'
  and table_name in ('agent_home_owner_preflights','agent_home_connection_catalogs','agent_home_model_connection_refs')
  and grantee in ('anon','authenticated','service_role')),'0','private S1 tables have no client or service-role grants');

select set_config('s1.catalog_b',atum.agent_home_catalog_ingest(current_setting('s1.owner')::uuid,
  current_setting('s1.agent')::uuid,pg_temp.catalog_input(current_setting('s1.device_b')::uuid,
    '30200000-0000-4000-8000-000000000010','30200000-0000-4000-8000-000000000011',repeat('d',64),1,1),true)::text,true);
select is(current_setting('s1.catalog_b')::jsonb->>'outcome','accepted','a Mac-signed sanitized catalog is accepted');
select is(current_setting('s1.catalog_b')::jsonb->>'previousCatalogRevision','1','the platform owns a positive initial catalog floor');
select is(current_setting('s1.catalog_b')::jsonb->>'catalogRevision','2','new content advances only the platform catalog revision');
select is(current_setting('s1.catalog_b')::jsonb->>'contentChanged','true','the first real content is a content change');
select is(atum.agent_home_catalog_ingest(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  pg_temp.catalog_input(current_setting('s1.device_b')::uuid,'30200000-0000-4000-8000-000000000016',
    '30200000-0000-4000-8000-000000000017',repeat('d',64),1,1)
    ||jsonb_build_object('ownerUserId','@other:placement-s1.test'),true)->>'reason','stale_home',
  'catalog ingest binds the exact platform owner identity');
select is(atum.agent_home_catalog_read(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  current_setting('s1.device_b')::uuid)->>'freshness','fresh','a fresh catalog is owner-visible');
select is(atum.agent_home_catalog_read(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  current_setting('s1.device_b')::uuid)#>>'{connections,0,connectionRef}','conn_codexplan00000001',
  'catalog projection exposes only the opaque connection reference');

select is(atum.agent_home_catalog_ingest(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  pg_temp.catalog_input(current_setting('s1.device_b')::uuid,'30200000-0000-4000-8000-000000000012',
    '30200000-0000-4000-8000-000000000013',repeat('d',64),1,1),true)->>'catalogRevision','2',
  'same content republish keeps the platform revision');
select is(atum.agent_home_catalog_ingest(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  pg_temp.catalog_input(current_setting('s1.device_b')::uuid,'30200000-0000-4000-8000-000000000014',
    '30200000-0000-4000-8000-000000000015',repeat('e',64),1,1),true)->>'reason','stale_catalog_revision',
  'changed content cannot reuse the Mac content revision');
select is(atum.agent_home_catalog_ingest(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  pg_temp.catalog_input(current_setting('s1.device_a')::uuid,'30200000-0000-4000-8000-000000000050',
    '30200000-0000-4000-8000-000000000051',repeat('f',64),1,1,null,'conn_codexplan00000002'),true)->>'outcome',
  'accepted','the current Mac advertises exact 2.4 capability through its sanitized catalog');

select ok((atum.agent_home_owner_snapshot(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid)
  #>>'{eligibleDevices,1,displayName}') in ('Mac A','Mac mini'),'snapshot exposes owner-named eligible devices');
select is(atum.agent_home_owner_snapshot(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid)
  #>>'{placement,location,deviceServiceId}',current_setting('s1.device_a'),'snapshot derives the authoritative current home');
select ok(not (atum.agent_home_owner_snapshot(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid)
  ->'placement' ? 'placementRevision'),'owner snapshot omits checkpoint-volatile placement revision');

select set_config('s1.preflight_key','30200000-0000-4000-8000-000000000020',true);
select set_config('s1.preflight_request','30200000-0000-4000-8000-000000000021',true);
select set_config('s1.preflight_input',jsonb_build_object('meta',pg_temp.owner_meta(current_setting('s1.preflight_request')::uuid),
  'idempotencyKey',current_setting('s1.preflight_key'),'agentPrincipal',current_setting('s1.agent'),
  'target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('s1.device_b')),
  'chosenModel',pg_temp.choice(current_setting('s1.device_b')::uuid),'catalogRevision',2,
  'expectedHomeEpoch',1,'expectedActiveMoveId',null)::text,true);
select is((select count(*)::text from jsonb_object_keys(current_setting('s1.preflight_input')::jsonb->'meta')),'3',
  'bearer-only owner metadata carries exactly requestId and the derived surface pair');
select ok(not (current_setting('s1.preflight_input')::jsonb->'meta' ? 'signature'),
  'the phone owner write reaches SQL without synthetic signing material');
select set_config('s1.preflight',atum.agent_home_owner_preflight(current_setting('s1.owner')::uuid,
  current_setting('s1.agent')::uuid,current_setting('s1.preflight_input')::jsonb)::text,true);
select is(current_setting('s1.preflight')::jsonb->>'outcome','ready','preflight accepts a fresh exact target catalog');
select is(current_setting('s1.preflight')::jsonb#>>'{common,featureLosses}','[]','preflight lists only actual losses');
select ok((current_setting('s1.preflight')::jsonb#>>'{common,featureInventoryRevision}')::bigint>=1,
  'the server assigns the feature inventory revision');
select ok((current_setting('s1.preflight')::jsonb#>>'{common,expiresAtPlatform}')::bigint>
  (current_setting('s1.preflight')::jsonb#>>'{common,evaluatedAtPlatform}')::bigint,'platform time owns preflight expiry');
select is(atum.agent_home_owner_preflight(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  current_setting('s1.preflight_input')::jsonb)#>>'{common,preflightId}',
  current_setting('s1.preflight')::jsonb#>>'{common,preflightId}','exact preflight replay keeps the accepted binding');
select is(pg_temp.err(format('select atum.agent_home_owner_preflight(%L::uuid,%L::uuid,%L::jsonb)',
  current_setting('s1.owner'),current_setting('s1.agent'),
  (current_setting('s1.preflight_input')::jsonb||jsonb_build_object('catalogRevision',3))::text)),
  'PT409:agent_home_idempotency_conflict','changed preflight replay conflicts');
select is(atum.agent_home_owner_preflight(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  current_setting('s1.preflight_input')::jsonb||jsonb_build_object('meta',
    pg_temp.owner_meta('30200000-0000-4000-8000-000000000022')))#>>'{common,preflightId}',
  current_setting('s1.preflight')::jsonb#>>'{common,preflightId}',
  'renewed owner metadata preserves the same effect identity');

select set_config('s1.move','30200000-0000-4000-8000-000000000030',true);
select set_config('s1.move_key','30200000-0000-4000-8000-000000000031',true);
select set_config('s1.accepted',jsonb_build_object(
  'preflightId',current_setting('s1.preflight')::jsonb#>>'{common,preflightId}',
  'preflightRevision',(current_setting('s1.preflight')::jsonb#>>'{common,preflightRevision}')::bigint,
  'expiresAtPlatform',(current_setting('s1.preflight')::jsonb#>>'{common,expiresAtPlatform}')::bigint,
  'featureInventoryRevision',(current_setting('s1.preflight')::jsonb#>>'{common,featureInventoryRevision}')::bigint,
  'catalogRevision',2,'chosenModel',pg_temp.choice(current_setting('s1.device_b')::uuid),
  'featureLosses',jsonb_build_array(),'lastCheckpointAtPlatform',
    current_setting('s1.preflight')::jsonb#>'{common,lastCheckpointAtPlatform}',
  'conversationOverrideCount',0,'checkpointLoss',jsonb_build_object('state','not_required'))::text,true);
select set_config('s1.move_input',jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),
  'moveId',current_setting('s1.move'),'idempotencyKey',current_setting('s1.move_key'),
  'agentPrincipal',current_setting('s1.agent'),
  'target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('s1.device_b')),
  'expectedHomeEpoch',1,'expectedActiveMoveId',null,'acceptedPreflight',current_setting('s1.accepted')::jsonb,
  'acceptCheckpointLoss',false)::text,true);
select set_config('s1.requested',atum.agent_home_owner_move_request(current_setting('s1.owner')::uuid,
  current_setting('s1.agent')::uuid,current_setting('s1.move_input')::jsonb)::text,true);
select is(current_setting('s1.requested')::jsonb->>'state','finishing_current_work','accepted Move starts by finishing current work');
select is(current_setting('s1.requested')::jsonb->>'baseMoveStatus','requested','owner progress maps the base move state');
select is(current_setting('s1.requested')::jsonb->>'sequence','1','the first progress sequence is one');
select is((select owner_chosen_model->>'connectionRef' from atum_private.agent_home_moves
  where move_id=current_setting('s1.move')::uuid),'conn_codexplan00000001','the move stages only the opaque chosen connection');

select is(atum.agent_home_catalog_ingest(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  pg_temp.catalog_input(current_setting('s1.device_b')::uuid,'30200000-0000-4000-8000-000000000032',
    '30200000-0000-4000-8000-000000000033',repeat('d',64),1,2,current_setting('s1.move')::uuid),true)
  ->>'catalogRevision','2','same-content target republish binds the move without a revision bump');
select is((select active_move_id::text from atum_private.agent_home_connection_catalogs
  where agent_principal=current_setting('s1.agent')::uuid and device_service_id=current_setting('s1.device_b')::uuid),
  current_setting('s1.move'),'the catalog is bound to the exact active move');

select is(atum.agent_home_owner_move_request(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  current_setting('s1.move_input')::jsonb||jsonb_build_object('moveId','30200000-0000-4000-8000-000000000034',
    'idempotencyKey','30200000-0000-4000-8000-000000000035'))#>>'{reason}',
  'another_move_in_progress','a stale second manual request sees the active move instead of silently winning');

select set_config('s1.supersede_preflight',atum.agent_home_owner_preflight(current_setting('s1.owner')::uuid,
  current_setting('s1.agent')::uuid,current_setting('s1.preflight_input')::jsonb||jsonb_build_object(
    'meta',pg_temp.owner_meta('30200000-0000-4000-8000-000000000036'),
    'idempotencyKey','30200000-0000-4000-8000-000000000037',
    'expectedActiveMoveId',current_setting('s1.move')))::text,true);
select set_config('s1.supersede_accepted',jsonb_build_object(
  'preflightId',current_setting('s1.supersede_preflight')::jsonb#>>'{common,preflightId}',
  'preflightRevision',(current_setting('s1.supersede_preflight')::jsonb#>>'{common,preflightRevision}')::bigint,
  'expiresAtPlatform',(current_setting('s1.supersede_preflight')::jsonb#>>'{common,expiresAtPlatform}')::bigint,
  'featureInventoryRevision',(current_setting('s1.supersede_preflight')::jsonb#>>'{common,featureInventoryRevision}')::bigint,
  'catalogRevision',2,'chosenModel',pg_temp.choice(current_setting('s1.device_b')::uuid),
  'featureLosses',jsonb_build_array(),'lastCheckpointAtPlatform',
    current_setting('s1.supersede_preflight')::jsonb#>'{common,lastCheckpointAtPlatform}',
  'conversationOverrideCount',0,'checkpointLoss',jsonb_build_object('state','not_required'))::text,true);
select set_config('s1.move_lost',current_setting('s1.move'),true);
select set_config('s1.move','30200000-0000-4000-8000-000000000038',true);
select is(atum.agent_home_owner_move_request(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),'moveId',current_setting('s1.move'),
    'idempotencyKey','30200000-0000-4000-8000-000000000039','agentPrincipal',current_setting('s1.agent'),
    'target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('s1.device_b')),
    'expectedHomeEpoch',1,'expectedActiveMoveId',current_setting('s1.move_lost'),
    'acceptedPreflight',current_setting('s1.supersede_accepted')::jsonb,'acceptCheckpointLoss',false))->>'state',
  'finishing_current_work','a fresh manual CAS explicitly supersedes the known uncommitted move');
select is(atum.agent_home_owner_move_progress(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  current_setting('s1.move_lost')::uuid)->>'reason','superseded','the losing owner observes failed/superseded progress');
select is(atum.agent_home_owner_move_progress(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  current_setting('s1.move_lost')::uuid)->>'oldHomeResumed','true','manual supersession leaves the source authoritative');

select set_config('s1.cancel',jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),
  'cancelId','30200000-0000-4000-8000-000000000040','idempotencyKey','30200000-0000-4000-8000-000000000041',
  'agentPrincipal',current_setting('s1.agent'),'moveId',current_setting('s1.move'),
  'expectedHomeEpoch',1,'expectedActiveMoveId',current_setting('s1.move'))::text,true);
select set_config('s1.cancelled',atum.agent_home_owner_move_cancel(current_setting('s1.owner')::uuid,
  current_setting('s1.agent')::uuid,current_setting('s1.cancel')::jsonb)::text,true);
select is(current_setting('s1.cancelled')::jsonb->>'state','failed','cancel emits a terminal owner progress record');
select is(current_setting('s1.cancelled')::jsonb->>'reason','owner_cancelled','cancel keeps the closed failure reason');
select is(current_setting('s1.cancelled')::jsonb->>'oldHomeResumed','true','pre-commit cancel leaves the old home authoritative');
select is(current_setting('s1.cancelled')::jsonb->>'sequence','2','cancel advances progress monotonically');

select is(atum.agent_home_catalog_read(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  current_setting('s1.device_b')::uuid)->>'freshness','stale','a catalog bound to a cancelled move remains displayable but stale');
select is(atum.agent_home_catalog_ingest(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  pg_temp.catalog_input(current_setting('s1.device_b')::uuid,'30200000-0000-4000-8000-000000000042',
    '30200000-0000-4000-8000-000000000043',repeat('d',64),1,1),true)->>'catalogRevision','2',
  'same-content current-home republish clears the cancelled move binding without a revision bump');

-- A second accepted request proves the commit re-evaluates the server inventory. Making
-- the source unreachable after acceptance adds the checkpoint-loss disclosure; commit
-- aborts before authority changes instead of accepting the stale loss set.
select set_config('s1.preflight2',atum.agent_home_owner_preflight(current_setting('s1.owner')::uuid,
  current_setting('s1.agent')::uuid,current_setting('s1.preflight_input')::jsonb||jsonb_build_object(
    'meta',pg_temp.owner_meta('30200000-0000-4000-8000-000000000044'),
    'idempotencyKey','30200000-0000-4000-8000-000000000045'))::text,true);
select set_config('s1.accepted2',jsonb_build_object(
  'preflightId',current_setting('s1.preflight2')::jsonb#>>'{common,preflightId}',
  'preflightRevision',(current_setting('s1.preflight2')::jsonb#>>'{common,preflightRevision}')::bigint,
  'expiresAtPlatform',(current_setting('s1.preflight2')::jsonb#>>'{common,expiresAtPlatform}')::bigint,
  'featureInventoryRevision',(current_setting('s1.preflight2')::jsonb#>>'{common,featureInventoryRevision}')::bigint,
  'catalogRevision',2,'chosenModel',pg_temp.choice(current_setting('s1.device_b')::uuid),
  'featureLosses',jsonb_build_array(),'lastCheckpointAtPlatform',
    current_setting('s1.preflight2')::jsonb#>'{common,lastCheckpointAtPlatform}',
  'conversationOverrideCount',0,'checkpointLoss',jsonb_build_object('state','not_required'))::text,true);
select set_config('s1.move2','30200000-0000-4000-8000-000000000046',true);
select is(atum.agent_home_owner_move_request(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),'moveId',current_setting('s1.move2'),
    'idempotencyKey','30200000-0000-4000-8000-000000000047','agentPrincipal',current_setting('s1.agent'),
    'target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('s1.device_b')),
    'expectedHomeEpoch',1,'expectedActiveMoveId',null,'acceptedPreflight',current_setting('s1.accepted2')::jsonb,
    'acceptCheckpointLoss',false))->>'state','finishing_current_work','a fresh request is accepted after cancel');
update atum_private.agent_home_moves set status='ready_to_commit' where move_id=current_setting('s1.move2')::uuid;
update atum_private.agent_home_readiness set received_at_platform=clock_timestamp(),reachable=false,
  home_accessible=false,runtime_usable=false,matrix_intake_working=false
  where home_id=current_setting('s1.home')::uuid and location_device_service_id=current_setting('s1.device_a')::uuid;
select is(atum.agent_home_move_commit(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  jsonb_build_object('moveId',current_setting('s1.move2'),'idempotencyKey','30200000-0000-4000-8000-000000000047',
    'expectedHomeEpoch',1,'expectedPlacementRevision',1))->>'reason','feature_losses_changed',
  'commit-time loss recomputation refuses a newly disclosed checkpoint loss');
select is((select location_device_service_id::text from atum_private.agent_home_placements
  where home_id=current_setting('s1.home')::uuid),current_setting('s1.device_a'),
  'commit-time preflight refusal preserves the old authoritative home');
select is((select owner_failure_reason from atum_private.agent_home_moves where move_id=current_setting('s1.move2')::uuid),
  'preflight_stale','owner progress records the closed preflight-stale failure');

-- Ready-to-commit has a platform expiry; before that expiry the owner may still
-- cancel and resume the old epoch.
update atum_private.agent_home_moves set status='ready_to_commit',abort_reason=null,owner_failure_reason=null,
  terminal_at=null,owner_ready_to_commit_at=clock_timestamp()-interval '16 minutes'
  where move_id=current_setting('s1.move2')::uuid;
update atum_private.agent_home_placements set active_move_id=current_setting('s1.move2')::uuid
  where home_id=current_setting('s1.home')::uuid;
select is(atum.agent_home_owner_move_progress(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  current_setting('s1.move2')::uuid)->>'reason','target_unavailable',
  'ready-to-commit expires before authority changes');
select is((select active_move_id::text from atum_private.agent_home_placements
    where home_id=current_setting('s1.home')::uuid),null,'ready expiry resumes the source epoch');
update atum_private.agent_home_moves set status='ready_to_commit',abort_reason=null,owner_failure_reason=null,
  terminal_at=null,owner_ready_to_commit_at=clock_timestamp()
  where move_id=current_setting('s1.move2')::uuid;
update atum_private.agent_home_placements set active_move_id=current_setting('s1.move2')::uuid
  where home_id=current_setting('s1.home')::uuid;
select is(atum.agent_home_owner_move_cancel(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),'cancelId','30200000-0000-4000-8000-000000000048',
    'idempotencyKey','30200000-0000-4000-8000-000000000049','agentPrincipal',current_setting('s1.agent'),
    'moveId',current_setting('s1.move2'),'expectedHomeEpoch',1,
    'expectedActiveMoveId',current_setting('s1.move2')))->>'reason','owner_cancelled',
  'cancel at ready-to-commit aborts before the epoch changes');

update atum_private.agent_home_moves set intent='manual',status='requested',abort_reason=null,
  owner_failure_reason=null,terminal_at=null,requested_at=clock_timestamp()-interval '16 minutes'
  where move_id=current_setting('s1.move2')::uuid;
update atum_private.agent_home_placements set active_move_id=current_setting('s1.move2')::uuid
  where home_id=current_setting('s1.home')::uuid;
select is(atum.agent_home_owner_move_progress(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  current_setting('s1.move2')::uuid)->>'reason','source_unreachable',
  'an unaccepted unreachable source expires with the source-unreachable producer');
update atum_private.agent_home_moves set intent='sleep_handoff',status='requested',abort_reason=null,
  owner_failure_reason=null,terminal_at=null,requested_at=clock_timestamp()-interval '16 minutes'
  where move_id=current_setting('s1.move2')::uuid;
update atum_private.agent_home_placements set active_move_id=current_setting('s1.move2')::uuid
  where home_id=current_setting('s1.home')::uuid;
select is(atum.agent_home_owner_move_progress(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  current_setting('s1.move2')::uuid)->>'reason','sleep_budget_elapsed',
  'sleep handoff expiry produces sleep_budget_elapsed');

-- Use the signed current-home write. The write
-- persists in the existing model-destination store and advances its canonical revision.
select set_config('s1.model_write',jsonb_build_object('meta',pg_temp.owner_meta('30200000-0000-4000-8000-000000000052'),
  'idempotencyKey','30200000-0000-4000-8000-000000000053','agentPrincipal',current_setting('s1.agent'),
  'currentHome',jsonb_build_object('kind','mac','deviceServiceId',current_setting('s1.device_a')),
  'expectedHomeId',current_setting('s1.home'),'expectedHomeEpoch',1,'expectedActiveMoveId',null,
  'expectedChoiceRevision',0,'choice',pg_temp.choice(current_setting('s1.device_a')::uuid,'conn_codexplan00000002'))::text,true);
select set_config('s1.model_receipt',atum.agent_home_owner_model_choice_write(current_setting('s1.owner')::uuid,
  current_setting('s1.agent')::uuid,current_setting('s1.model_write')::jsonb)::text,true);
select is(current_setting('s1.model_receipt')::jsonb->>'outcome','applied','current-home model choice is persisted');
select is(current_setting('s1.model_receipt')::jsonb->>'choiceRevision','1','the existing destination revision advances');
select is((select connection_ref from atum_private.agent_home_model_connection_refs
  where owner_principal=current_setting('s1.owner')::uuid and agent_principal=current_setting('s1.agent')::uuid),
  'conn_codexplan00000002','only the opaque connection reference is stored beside the choice');
select is((select source||':'||model||':'||effort from atum_private.matrix_model_destination_choices
  where owner=current_setting('s1.owner')::uuid and agent=current_setting('s1.agent')::uuid),
  'chatgpt_plan:gpt-5.6-luna:medium','2.5 reuses the canonical model destination row');
select is(atum.agent_home_owner_model_choice_write(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  current_setting('s1.model_write')::jsonb)->>'outcome','replay','exact model-choice replay returns replay without another revision');
select is((select revision::text from atum_private.matrix_model_destination_state where owner=current_setting('s1.owner')::uuid
  and agent=current_setting('s1.agent')::uuid),'1','model-choice replay does not double-increment the destination revision');

select is(atum.matrix_model_destination_write(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  jsonb_build_object('profile','atum.model-choice/1.3','requestId','30200000-0000-4000-8000-000000000057',
    'expectedRevision',1,'policyDigest',(select policy_digest from atum_private.matrix_model_policy where singleton),
    'choice',jsonb_build_object('destination','mac:'||current_setting('s1.device_a'),'source','chatgpt_plan',
      'model','gpt-5.6-luna','effort','high')))->>'revision','2',
  'the legacy 0249 destination writer advances the one canonical revision');
select is((select choice_revision::text from atum_private.agent_home_model_connection_refs
    where owner_principal=current_setting('s1.owner')::uuid and agent_principal=current_setting('s1.agent')::uuid),
  '2','legacy writes synchronize the placement projection revision');
select is((select choice->>'effort' from atum_private.agent_home_model_connection_refs
    where owner_principal=current_setting('s1.owner')::uuid and agent_principal=current_setting('s1.agent')::uuid),
  'high','legacy writes synchronize choice content while retaining the opaque connection reference');

update atum_private.agent_home_connection_catalogs set effective_fresh_until_platform=clock_timestamp()-interval '1 second'
  where owner_principal=current_setting('s1.owner')::uuid and agent_principal=current_setting('s1.agent')::uuid
    and device_service_id=current_setting('s1.device_a')::uuid;
select is(atum.agent_home_owner_model_choice_write(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  current_setting('s1.model_write')::jsonb||jsonb_build_object('idempotencyKey','30200000-0000-4000-8000-000000000054',
    'expectedChoiceRevision',2))#>>'{reason}','catalog_stale','a stale catalog may display but cannot back a model write');

select ok((select sequence>1 from atum_private.agent_home_platform_sequences
    where owner_principal=current_setting('s1.owner')::uuid and agent_principal=current_setting('s1.agent')::uuid),
  'platform envelope sequences advance monotonically for the owner/agent authority');
select is((select count(*)::text from atum_private.agent_home_model_connection_refs where choice::text ~* 'token|secret|accountId'),
  '0','model connection state contains no token, secret or provider account identifier');

update atum_private.agent_home_moves set status='committed',committed_home_epoch=2,committed_placement_revision=2,
  committed_at=clock_timestamp(),terminal_at=clock_timestamp(),abort_reason=null,owner_failure_reason=null
  where move_id=current_setting('s1.move2')::uuid;
update atum_private.agent_home_placements set location_kind='mac',
  location_device_service_id=current_setting('s1.device_b')::uuid,home_epoch=2,placement_revision=2,active_move_id=null
  where home_id=current_setting('s1.home')::uuid;
select is(atum.agent_home_owner_move_cancel(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
  jsonb_build_object('meta',pg_temp.owner_meta(gen_random_uuid()),'cancelId','30200000-0000-4000-8000-000000000055',
    'idempotencyKey','30200000-0000-4000-8000-000000000056','agentPrincipal',current_setting('s1.agent'),
    'moveId',current_setting('s1.move2'),'expectedHomeEpoch',1,
    'expectedActiveMoveId',current_setting('s1.move2')))->>'reason','committed_epoch_preserved',
  'cancel after commit reports committed_epoch_preserved despite the advanced epoch');

select * from finish();
rollback;
