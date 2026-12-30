-- D1 cloud steady-state reserve -> verified archive -> atomic commit and standing feed fact.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql
select atum.matrix_human_user_record(current_setting('f.owner')::uuid,'https://authority.test/',
  '01JDRVCMPNXQ7R8S9T0V2W3X4Y','@owner:authority.test');

create function pg_temp.signed_meta(p_sequence bigint) returns jsonb language sql as $fn$
  select jsonb_build_object('requestId',gen_random_uuid(),'commandId',gen_random_uuid(),
    'signer','cloud_workload','signerKeyId',current_setting('c.controller_key'),
    'deviceServiceId',current_setting('f.executor'),'sequence',p_sequence,
    'issuedAt',floor(extract(epoch from clock_timestamp()-interval '1 second')*1000)::bigint,
    'expiresAt',floor(extract(epoch from clock_timestamp()+interval '1 hour')*1000)::bigint,
    'nonce',atum_private.b64u(extensions.gen_random_bytes(32)),'signature',repeat('B',86))
$fn$;

create function pg_temp.fence() returns jsonb language sql as $fn$
  select jsonb_build_object('ownerUserId',(select matrix_user from atum_private.human_matrix_users
      where principal=current_setting('f.owner')::uuid),'agentPrincipal',current_setting('f.agent'),
    'homeId',current_setting('c.home'),'homeEpoch',p.home_epoch,'executorTerm',e.executor_term,
    'leaseId',e.lease_id,'leaseExpiresAtPlatform',floor(extract(epoch from e.lease_expires)*1000)::bigint,
    'operation',jsonb_build_object('kind','invocation','id',current_setting('f.invocation')))
  from atum_private.agent_home_placements p,
    atum_private.agent_home_current_executor(current_setting('f.owner')::uuid,
      current_setting('f.agent')::uuid) e
  where p.home_id=current_setting('c.home')::uuid
$fn$;

select set_config('c.controller_key',(select atum_private.key_id(public_key) from (
  select decode('302a300506032b6570032100'||repeat('55',32),'hex') public_key) key),true);
insert into atum_private.cloud_controller_signing_keys(key_id,controller,public_key,state)
values(current_setting('c.controller_key'),'16100000-0000-4000-8000-000000000001',
  decode('302a300506032b6570032100'||repeat('55',32),'hex'),'active');

insert into atum_private.cloud_agent_home(agent_principal,owner_principal,generation,manifest_key,
  manifest_sha256,size_bytes,image_digest,config_digest,quiesced,parent_generation,
  committed_lease_generation,committed_invocation,committed_at)
values(current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,1,
  'v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/generations/1.manifest',
  repeat('1',64),100,'sha256:'||repeat('2',64),'sha256:'||repeat('3',64),true,0,1,null,clock_timestamp());

select set_config('c.home',atum.matrix_agent_home_read(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid)->>'homeId',true);
select set_config('c.checkpoint','36400000-0000-4000-8000-000000000001',true);
select set_config('c.fence',pg_temp.fence()::text,true);
select set_config('c.reserve',atum.agent_home_cloud_checkpoint_reserve(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.signed_meta(1),'checkpointId',current_setting('c.checkpoint'),
    'expectedPlacementRevision',1,'fence',current_setting('c.fence')::jsonb),true)::text,true);
select is(current_setting('c.reserve')::jsonb->>'outcome','reserved',
  'steady-state cloud checkpoint reserves generation N+1');
select is(current_setting('c.reserve')::jsonb->>'generation','2',
  'reserve binds the selected parent generation');

select set_config('c.upload',atum.agent_home_cloud_checkpoint_archive_upload_begin(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  current_setting('c.checkpoint')::uuid,2,222)::text,true);
select is(current_setting('c.upload')::jsonb->>'outcome','upload',
  'periodic archive uses the shared private TUS binding');
select is(atum.agent_home_cloud_checkpoint_archive_upload_complete(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  current_setting('c.checkpoint')::uuid,2,
  (current_setting('c.upload')::jsonb->>'uploadToken')::uuid,222,repeat('a',64))->>'outcome',
  'stored','archive enters ready only after exact bytes are reported');

select set_config('c.capture',jsonb_build_object('meta',pg_temp.signed_meta(2),
  'fence',current_setting('c.fence')::jsonb,'expectedPlacementRevision',1,
  'generation',2,'parentGeneration',1,'dirty',true,'reason','cadence_dirty',
  'manifestSha256',repeat('b',64),'includedFiles',2,'skipped',jsonb_build_array(),
  'consistency',jsonb_build_object('writersQuiesced',true,'sqliteMethod','sqlite_backup',
    'stableFilesStaged',true))::text,true);
select set_config('c.home_ref',jsonb_build_object('generation',2,
  'manifestKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/generations/2.manifest',
  'manifestSha256',repeat('b',64),'sizeBytes',222,'imageDigest','sha256:'||repeat('2',64),
  'configDigest','sha256:'||repeat('3',64),'quiesced',true)::text,true);
select is(atum.agent_home_cloud_periodic_checkpoint_commit(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  current_setting('c.checkpoint')::uuid,current_setting('c.capture')::jsonb,
  current_setting('c.home_ref')::jsonb,true)->>'outcome','committed',
  'periodic commit advances HomeStore, checkpoint and placement atomically');
select is((select selected_generation||':'||placement_revision from atum_private.agent_home_placements
    where home_id=current_setting('c.home')::uuid),'2:2','placement selects the verified generation once');
select is((select generation||':'||manifest_sha256 from atum_private.cloud_agent_home
    where agent_principal=current_setting('f.agent')::uuid),'2:'||repeat('b',64),
  'cloud HomeStore pointer names the same committed generation');
select is((select manifest_sha256 from atum_private.agent_home_checkpoint_archives
    where checkpoint_id=current_setting('c.checkpoint')::uuid),repeat('b',64),
  'commit binds the verified archive to the portable manifest');

select set_config('c.standing',atum.agent_home_cloud_standing(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),
  current_setting('f.executor')::uuid)::text,true);
select is(current_setting('c.standing')::jsonb#>>'{placement,selectedGeneration}','2',
  'steady-state feed binding returns the current placement');
select is(current_setting('c.standing')::jsonb#>>'{latestVerifiedArchive,archiveSha256}',repeat('a',64),
  'standing fact projects only the selected committed upload-verified ready archive');

select is(atum.agent_home_cloud_checkpoint_reserve(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('meta',pg_temp.signed_meta(3),'checkpointId',gen_random_uuid(),
    'expectedPlacementRevision',2,'fence',jsonb_set(pg_temp.fence(),'{executorTerm}',
      to_jsonb((pg_temp.fence()->>'executorTerm')::bigint+1))),true)#>>'{reason}',
  'stale_executor_term','reserve is fenced by the live executor term');

select * from finish();
rollback;
