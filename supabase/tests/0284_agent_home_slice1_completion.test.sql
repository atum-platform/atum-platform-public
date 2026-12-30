-- Agent home 2.1 slice-1 completion: archive custody, universal executor term,
-- pre-drain publication delivery and targeted inline claims.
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

create temporary sequence completion_replay_sequence;
create function pg_temp.replay() returns jsonb language plpgsql as $fn$
declare v_sequence bigint:=nextval('completion_replay_sequence');
  v_now bigint:=floor(extract(epoch from clock_timestamp())*1000)::bigint;
begin
  return jsonb_build_object('commandId',gen_random_uuid(),'sequence',v_sequence,'issuedAt',v_now-1000,
    'expiresAt',v_now+300000,'nonce',lpad(v_sequence::text,43,'C'));
end $fn$;

select set_config('c.owner',atum.matrix_resolve_principal('https://completion.test/','OWNER')->>'principal',true);
select set_config('c.agent',atum.matrix_assign_agent(current_setting('c.owner')::uuid,'https://completion.test/',
  'agent','@agent:completion.test')::text,true);
select atum.matrix_human_user_record(current_setting('c.owner')::uuid,'https://completion.test/',
  'OWNER','@owner:completion.test');
select set_config('c.executor','28400000-0000-4000-8000-000000000001',true);
select set_config('c.device_a','28400000-0000-4000-8000-000000000002',true);
select set_config('c.device_b','28400000-0000-4000-8000-000000000003',true);
select set_config('c.begin',atum.matrix_local_executor_begin(current_setting('c.owner')::uuid,
  current_setting('c.executor')::uuid,'enroll',current_setting('c.agent')::uuid,'MAC-COMPLETION')::text,true);
select atum.matrix_executor_finish(current_setting('c.owner')::uuid,current_setting('c.executor')::uuid,
  (current_setting('c.begin')::jsonb->>'operationId')::uuid,'CompletionA',clock_timestamp()+interval '1 hour');

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('c.device_a')::uuid,current_setting('c.owner')::uuid,'Completion A','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:completion.test',current_setting('c.begin')::jsonb->>'deviceId',
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('41',91),'hex'),decode(repeat('42',91),'hex'))) keys(identity_key,approval_key);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('c.device_b')::uuid,current_setting('c.owner')::uuid,'Completion B','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:completion.test','MAC-COMPLETION-B','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,
  array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('51',91),'hex'),decode(repeat('52',91),'hex'))) keys(identity_key,approval_key);

select set_config('c.grant',atum.matrix_executor_lease(current_setting('c.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('c.executor'),'protocol',2))::text,true);
delete from atum_private.cloud_lease_generations where agent=current_setting('c.agent')::uuid;
select set_config('c.home',atum.matrix_agent_home_read(current_setting('c.owner')::uuid,
  current_setting('c.agent')::uuid)->>'homeId',true);
select ok(current_setting('c.home')::uuid is not null,
  'a Mac-only agent with no policy generation still initializes its one home');
select is((select executor_term::text from atum_private.agent_home_current_executor(
  current_setting('c.owner')::uuid,current_setting('c.agent')::uuid)),'1',
  'the legacy Mac-only lease receives executor term one instead of disappearing');
select set_config('c.grant',atum.matrix_executor_lease(current_setting('c.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('c.executor'),'protocol',2,
    'leaseToken',(select token from atum_private.matrix_executor_leases
      where agent=current_setting('c.agent')::uuid)))::text,true);
select is(current_setting('c.grant')::jsonb#>>'{selection,generation}','1',
  'every protocol-2 Mac grant carries the executor generation in the existing selection shape');
select is(current_setting('c.grant')::jsonb#>>'{selection,yield}','false',
  'the universal executor term does not turn an ordinary held lease into a yield');
select set_config('c.unplaced_agent','28400000-0000-4000-8000-000000000099',true);
select is(pg_temp.err(format('select atum.agent_home_seal_binding(%L::uuid,%L::uuid,%L::jsonb)',
  current_setting('c.owner'),current_setting('c.unplaced_agent'),jsonb_build_object(
    'deviceServiceId',current_setting('c.device_a'),'fence',jsonb_build_object(
      'ownerUserId','@owner:completion.test','agentPrincipal',current_setting('c.unplaced_agent'),
      'homeId',gen_random_uuid(),'homeEpoch',1,'executorTerm',1,'leaseId',gen_random_uuid(),
      'leaseExpiresAtPlatform',floor(extract(epoch from clock_timestamp()+interval '1 minute')*1000)::bigint,
      'operation',jsonb_build_object('kind','invocation','id',gen_random_uuid())),
    'replay',pg_temp.replay(),'signerKeyId',(select identity_key_id from atum_private.device_services
      where device_service_id=current_setting('c.device_a')::uuid),'signatureValid',true)::text)),
  '42501:agent_home_denied','a custody read for an unplaced agent is denied instead of creating a placement');
select is((select count(*)::text from atum_private.agent_home_placements
  where agent_principal=current_setting('c.unplaced_agent')::uuid),'0',
  'key/archive read admission has no agent_home_ensure side effect');

select set_config('c.operation','28400000-0000-4000-8000-000000000010',true);
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,
  fence,state,expires_at,admission,lease_token)
select '!completion:test','$source',current_setting('c.agent')::uuid,current_setting('c.owner')::uuid,
  current_setting('c.executor')::uuid,repeat('a',64),'OWNER',x.device,current_setting('c.operation')::uuid,
  'dispatched',clock_timestamp()+interval '20 minutes','automatic',l.token
from atum.matrix_executors x join atum_private.matrix_executor_leases l on l.executor=x.id
where x.id=current_setting('c.executor')::uuid;
select set_config('c.signer',(select identity_key_id from atum_private.device_services
  where device_service_id=current_setting('c.device_a')::uuid),true);

create function pg_temp.fence() returns jsonb language sql as $fn$
  select jsonb_build_object('ownerUserId','@owner:completion.test','agentPrincipal',current_setting('c.agent'),
    'homeId',current_setting('c.home'),'homeEpoch',(select home_epoch from atum_private.agent_home_placements
      where home_id=current_setting('c.home')::uuid),
    'executorTerm',(select generation from atum_private.cloud_lease_generations
      where agent=current_setting('c.agent')::uuid),
    'leaseId',l.token,'leaseExpiresAtPlatform',floor(extract(epoch from l.expires_at)*1000)::bigint,
    'operation',jsonb_build_object('kind','invocation','id',current_setting('c.operation')))
  from atum_private.matrix_executor_leases l where l.agent=current_setting('c.agent')::uuid
$fn$;

select set_config('c.checkpoint2','28400000-0000-4000-8000-000000000020',true);
select is(atum.agent_home_checkpoint_reserve(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,
  jsonb_build_object('checkpointId',current_setting('c.checkpoint2'),'expectedPlacementRevision',1,
    'fence',pg_temp.fence(),'replay',pg_temp.replay(),'signerKeyId',current_setting('c.signer'),
    'signatureValid',true))->>'generation','2','checkpoint generation two is reserved');
select set_config('c.upload2',atum.agent_home_checkpoint_archive_upload_begin(current_setting('c.owner')::uuid,
  current_setting('c.agent')::uuid,current_setting('c.device_a')::uuid,2,
  current_setting('c.checkpoint2')::uuid,4096)::text,true);
select is(current_setting('c.upload2')::jsonb->>'outcome','upload','the archive store mints one bounded upload lease');
select matches(current_setting('c.upload2')::jsonb->>'path',
  '^agent-home/v2[.]1/.+/generations/2/.+[.]sealed$',
  'the server-built object key binds owner, agent, home and generation');
select is(atum.agent_home_checkpoint_archive_upload_begin(current_setting('c.owner')::uuid,
  current_setting('c.agent')::uuid,current_setting('c.device_a')::uuid,2,
  current_setting('c.checkpoint2')::uuid,4096)->>'outcome','busy','a concurrent writer cannot replace the generation bytes');
select ok((atum.agent_home_checkpoint_archive_upload_begin(current_setting('c.owner')::uuid,
  current_setting('c.agent')::uuid,current_setting('c.device_a')::uuid,2,
  current_setting('c.checkpoint2')::uuid,4096)->>'retryAfterSeconds')::integer between 1 and 90,
  'a busy upload returns a bounded retry delay no longer than the 90-second attempt');
select is(pg_temp.err(format('select atum.agent_home_checkpoint_archive_upload_complete(%L::uuid,%L::uuid,%L::uuid,2,%L::uuid,%L::uuid,4096,%L)',
  current_setting('c.owner'),current_setting('c.agent'),current_setting('c.device_a'),
  current_setting('c.checkpoint2'),gen_random_uuid(),repeat('b',64))),
  'PT409:agent_home_archive_conflict','only the upload lease holder may bind the archive digest');
select is(atum.agent_home_checkpoint_archive_upload_complete(current_setting('c.owner')::uuid,
  current_setting('c.agent')::uuid,current_setting('c.device_a')::uuid,2,
  current_setting('c.checkpoint2')::uuid,(current_setting('c.upload2')::jsonb->>'uploadToken')::uuid,
  4096,repeat('b',64))->>'sha256',repeat('b',64),'the stored ciphertext digest is recorded exactly');
select is(pg_temp.err(format('select atum.agent_home_checkpoint_archive_read(%L::uuid,%L::uuid,%L::uuid,2)',
  current_setting('c.owner'),current_setting('c.agent'),current_setting('c.device_a'))),'PT404:agent_home_archive_not_found',
  'an uploaded but uncommitted generation is not readable');
select is(atum.agent_home_checkpoint_commit(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,
  jsonb_build_object('checkpointId',current_setting('c.checkpoint2'),'generation',2,'parentGeneration',1,
    'expectedHomeEpoch',1,'expectedPlacementRevision',1,'manifestSha256',repeat('d',64),'uploadVerified',true,
    'fence',pg_temp.fence(),'replay',pg_temp.replay(),'signerKeyId',current_setting('c.signer'),
    'signatureValid',true))->>'outcome','committed','only the digest-bound archive can commit');
select is(atum.agent_home_checkpoint_archive_read(current_setting('c.owner')::uuid,
  current_setting('c.agent')::uuid,current_setting('c.device_a')::uuid,2)->>'manifestSha256',repeat('d',64),
  'archive read binds the ciphertext to the committed manifest digest');
select is(atum.agent_home_checkpoint_archive_upload_begin(current_setting('c.owner')::uuid,
  current_setting('c.agent')::uuid,current_setting('c.device_a')::uuid,2,
  current_setting('c.checkpoint2')::uuid,4096)->>'sha256',repeat('b',64),
  'an exact upload replay returns the immutable stored digest');

select set_config('c.checkpoint_missing','28400000-0000-4000-8000-000000000021',true);
select atum.agent_home_checkpoint_reserve(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,
  jsonb_build_object('checkpointId',current_setting('c.checkpoint_missing'),'expectedPlacementRevision',2,
    'fence',pg_temp.fence(),'replay',pg_temp.replay(),'signerKeyId',current_setting('c.signer'),
    'signatureValid',true));
select set_config('c.stale_upload',atum.agent_home_checkpoint_archive_upload_begin(
  current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,current_setting('c.device_a')::uuid,3,
  current_setting('c.checkpoint_missing')::uuid,2048)::text,true);
update atum_private.agent_home_checkpoint_archives set upload_expires_at=clock_timestamp()-interval '1 second'
  where checkpoint_id=current_setting('c.checkpoint_missing')::uuid;
select set_config('c.takeover_upload',atum.agent_home_checkpoint_archive_upload_begin(
  current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,current_setting('c.device_a')::uuid,3,
  current_setting('c.checkpoint_missing')::uuid,2048)::text,true);
select isnt(current_setting('c.takeover_upload')::jsonb->>'uploadToken',
  current_setting('c.stale_upload')::jsonb->>'uploadToken','a new begin takes over an upload attempt older than 90 seconds');
select isnt(current_setting('c.takeover_upload')::jsonb->>'path',current_setting('c.stale_upload')::jsonb->>'path',
  'a takeover gets a new server-built path so the stale signed token cannot overwrite the accepted attempt');
select is(atum.agent_home_checkpoint_commit(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,
  jsonb_build_object('checkpointId',current_setting('c.checkpoint_missing'),'generation',3,'parentGeneration',2,
    'expectedHomeEpoch',1,'expectedPlacementRevision',2,'manifestSha256',repeat('e',64),'uploadVerified',true,
    'fence',pg_temp.fence(),'replay',pg_temp.replay(),'signerKeyId',current_setting('c.signer'),
    'signatureValid',true))->>'outcome','verification_failed','a Mac cannot self-assert upload verification without archive bytes');
select is((select selected_generation::text||':'||placement_revision from atum_private.agent_home_placements
  where home_id=current_setting('c.home')::uuid),'2:2','missing archive bytes leave the prior generation selected');

select set_config('c.move','28400000-0000-4000-8000-000000000030',true);
select set_config('c.move_key','28400000-0000-4000-8000-000000000031',true);
select is(atum.agent_home_move_request(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,
  jsonb_build_object('moveId',current_setting('c.move'),'idempotencyKey',current_setting('c.move_key'),
    'intent','manual','target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('c.device_b')),
    'expectedHomeEpoch',1,'expectedPlacementRevision',2))->>'outcome','requested','manual move enters requested');
select set_config('c.signer_b',(select identity_key_id from atum_private.device_services
  where device_service_id=current_setting('c.device_b')::uuid),true);
select is(atum.agent_home_seal_binding(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,
  jsonb_build_object('deviceServiceId',current_setting('c.device_b'),'fence',pg_temp.fence(),
    'replay',pg_temp.replay(),'signerKeyId',current_setting('c.signer_b'),'signatureValid',true))->>'homeId',
  current_setting('c.home'),'the active move target may obtain archive/key custody');
select is(pg_temp.err(format('select atum.agent_home_seal_binding(%L::uuid,%L::uuid,%L::jsonb)',
  current_setting('c.owner'),current_setting('c.agent'),jsonb_build_object(
    'deviceServiceId','28400000-0000-4000-8000-000000000099','fence',pg_temp.fence(),
    'replay',pg_temp.replay(),'signerKeyId',repeat('Z',43),'signatureValid',true)::text)),
  '42501:agent_home_denied','an unrelated or iOS-only device is refused archive/key custody');
select set_config('c.payload64',encode(convert_to('{"msgtype":"m.text","body":"pre-drain"}','UTF8'),'base64'),true);
select set_config('c.outbox','28400000-0000-4000-8000-000000000032',true);
select set_config('c.enqueue',atum.agent_home_publication_enqueue(current_setting('c.owner')::uuid,
  current_setting('c.agent')::uuid,jsonb_build_object('fence',pg_temp.fence(),
    'expectedPlacementRevision',2,'moveSerializationRevision',2,'outboxId',current_setting('c.outbox'),
    'roomId','!completion:test','transactionId','txn-pre-drain',
    'payloadSha256',encode(extensions.digest(decode(current_setting('c.payload64'),'base64'),'sha256'),'hex'),
    'replay',pg_temp.replay()),current_setting('c.signer'),true,'m.room.message',
    current_setting('c.payload64'),0,1)::text,true);
select is(current_setting('c.enqueue')::jsonb->>'state','queued',
  'a result produced under the source epoch is accepted before drain acknowledgement');
select is((select source_move_id::text from atum_private.agent_home_publication_outbox
  where outbox_id=current_setting('c.outbox')::uuid),current_setting('c.move'),
  'the admitted row keeps durable provenance for the move it must finish before');
select is(pg_temp.err(format($sql$select atum.agent_home_publication_enqueue(%L::uuid,%L::uuid,%L::jsonb,%L,true,'m.room.message',%L,0,1)$sql$,
  current_setting('c.owner'),current_setting('c.agent'),
  (jsonb_build_object('fence',pg_temp.fence(),'expectedPlacementRevision',2,'moveSerializationRevision',2,
    'outboxId',current_setting('c.outbox'),'roomId','!completion:test','transactionId','txn-changed',
    'payloadSha256',encode(extensions.digest(decode(current_setting('c.payload64'),'base64'),'sha256'),'hex'),
    'replay',pg_temp.replay()))::text,current_setting('c.signer'),current_setting('c.payload64'))),
  'PT409:agent_home_idempotency_conflict','a changed replay remains a distinct conflict');
select is(atum.agent_home_move_drain_ack(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,
  jsonb_build_object('moveId',current_setting('c.move'),'result','quiesced','fence',pg_temp.fence(),
    'replay',pg_temp.replay(),'signerKeyId',current_setting('c.signer'),'signatureValid',true))->>'outcome',
  'draining','source drain acknowledgement closes new publication admission');
select is(atum.agent_home_publication_enqueue(current_setting('c.owner')::uuid,
  current_setting('c.agent')::uuid,jsonb_build_object('fence',pg_temp.fence(),
    'expectedPlacementRevision',2,'moveSerializationRevision',2,'outboxId',current_setting('c.outbox'),
    'roomId','!completion:test','transactionId','txn-pre-drain',
    'payloadSha256',encode(extensions.digest(decode(current_setting('c.payload64'),'base64'),'sha256'),'hex'),
    'replay',pg_temp.replay()),current_setting('c.signer'),true,'m.room.message',
    current_setting('c.payload64'),0,1)->>'state','queued',
  'a byte-identical existing outbox retry returns its stored receipt after drain acknowledgement');
select is(atum.agent_home_publication_enqueue(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,
  jsonb_build_object('fence',pg_temp.fence(),'expectedPlacementRevision',2,'moveSerializationRevision',2,
    'outboxId','28400000-0000-4000-8000-000000000033','roomId','!completion:test',
    'transactionId','txn-after-drain','payloadSha256',repeat('f',64)),current_setting('c.signer'),true)->>'reason',
  'move_in_progress','a result first offered after drain acknowledgement is explicitly refused');

select set_config('c.checkpoint3','28400000-0000-4000-8000-000000000022',true);
select atum.agent_home_checkpoint_reserve(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,
  jsonb_build_object('checkpointId',current_setting('c.checkpoint3'),'expectedPlacementRevision',2,
    'fence',pg_temp.fence(),'replay',pg_temp.replay(),'signerKeyId',current_setting('c.signer'),
    'signatureValid',true));
select set_config('c.upload3',atum.agent_home_checkpoint_archive_upload_begin(current_setting('c.owner')::uuid,
  current_setting('c.agent')::uuid,current_setting('c.device_a')::uuid,3,
  current_setting('c.checkpoint3')::uuid,8192)::text,true);
select atum.agent_home_checkpoint_archive_upload_complete(current_setting('c.owner')::uuid,
  current_setting('c.agent')::uuid,current_setting('c.device_a')::uuid,3,
  current_setting('c.checkpoint3')::uuid,(current_setting('c.upload3')::jsonb->>'uploadToken')::uuid,
  8192,repeat('c',64));
select is(atum.agent_home_checkpoint_commit(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,
  jsonb_build_object('checkpointId',current_setting('c.checkpoint3'),'generation',3,'parentGeneration',2,
    'expectedHomeEpoch',1,'expectedPlacementRevision',2,'manifestSha256',repeat('f',64),'uploadVerified',true,
    'fence',pg_temp.fence(),'replay',pg_temp.replay(),'signerKeyId',current_setting('c.signer'),
    'signatureValid',true))->>'outcome','committed','the final move checkpoint is committed');
insert into atum_private.agent_home_publication_outbox(outbox_id,home_id,owner_principal,agent_principal,
    home_epoch,executor_term,lease_id,operation_kind,operation_id,placement_revision,room_id,transaction_id,
    payload_sha256,state,refusal_reason,source_move_id)
select '28400000-0000-4000-8000-000000000034',home_id,owner_principal,agent_principal,home_epoch,
  executor_term,lease_id,operation_kind,gen_random_uuid(),placement_revision,room_id,'txn-terminal-refused',
  repeat('9',64),'refused','matrix_error',source_move_id
from atum_private.agent_home_publication_outbox where outbox_id=current_setting('c.outbox')::uuid;
select is(pg_temp.err(format('select atum.agent_home_move_commit(%L::uuid,%L::uuid,%L::jsonb)',
  current_setting('c.owner'),current_setting('c.agent'),jsonb_build_object('moveId',current_setting('c.move'),
    'idempotencyKey',current_setting('c.move_key'),'expectedHomeEpoch',1,'expectedPlacementRevision',3)::text)),
  'PT409:agent_home_publication_in_flight','move commit waits for every pre-drain outbox row, not only a live send lease');
select set_config('c.claim',atum.agent_home_publication_claim_one(current_setting('c.outbox')::uuid,
  'inline-test',45)::text,true);
select is(current_setting('c.claim')::jsonb#>>'{rows,0,outboxId}',current_setting('c.outbox'),
  'the enqueue path targets its own durable row immediately');
select set_config('c.worker_lease',current_setting('c.claim')::jsonb#>>'{rows,0,leaseToken}',true);
select is(atum.agent_home_publication_lease(current_setting('c.outbox')::uuid,'inline-test',
  current_setting('c.worker_lease')::uuid,45)->>'outcome','sending',
  'the pre-drain row may cross the final send fence after drain acknowledgement');
select is(atum.agent_home_publication_complete(current_setting('c.outbox')::uuid,'inline-test',
  current_setting('c.worker_lease')::uuid,'$pre-drain:completion.test')->>'outcome','published',
  'the source-epoch result publishes exactly once before move commit');
select is(atum.agent_home_publication_enqueue(current_setting('c.owner')::uuid,
  current_setting('c.agent')::uuid,jsonb_build_object('fence',pg_temp.fence(),
    'expectedPlacementRevision',2,'moveSerializationRevision',2,'outboxId',current_setting('c.outbox'),
    'roomId','!completion:test','transactionId','txn-pre-drain',
    'payloadSha256',encode(extensions.digest(decode(current_setting('c.payload64'),'base64'),'sha256'),'hex'),
    'replay',pg_temp.replay()),current_setting('c.signer'),true,'m.room.message',
    current_setting('c.payload64'),0,1)->>'state','published',
  'a completed retry returns the stored receipt even after terminal payload erasure');
select set_config('c.committed_move',atum.agent_home_move_commit(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,
  jsonb_build_object('moveId',current_setting('c.move'),'idempotencyKey',current_setting('c.move_key'),
    'expectedHomeEpoch',1,'expectedPlacementRevision',3))::text,true);
select is(current_setting('c.committed_move')::jsonb->>'outcome','committed',
  'move commit proceeds only after the source outbox is final');
select is(current_setting('c.committed_move')::jsonb#>>'{publicationFailures,0,state}','refused',
  'terminal publication rows do not block forever and are surfaced in the owner move receipt');
select is((select home_epoch::text||':'||placement_revision from atum_private.agent_home_placements
  where home_id=current_setting('c.home')::uuid),'2:4','move advances authority once after publication completion');

select ok(has_function_privilege('service_role',f,'EXECUTE')
    and not has_function_privilege('anon',f,'EXECUTE')
    and not has_function_privilege('authenticated',f,'EXECUTE')
    and not has_function_privilege('public',f,'EXECUTE'),f||' is service-role only')
from unnest(array[
  'atum.agent_home_seal_binding(uuid,uuid,jsonb)',
  'atum.agent_home_checkpoint_archive_upload_begin(uuid,uuid,uuid,bigint,uuid,bigint)',
  'atum.agent_home_checkpoint_archive_upload_check(uuid,uuid,uuid,bigint,uuid,uuid,bigint)',
  'atum.agent_home_checkpoint_archive_upload_complete(uuid,uuid,uuid,bigint,uuid,uuid,bigint,text)',
  'atum.agent_home_checkpoint_archive_read(uuid,uuid,uuid,bigint)',
  'atum.agent_home_publication_claim_one(uuid,text,integer)',
  'atum.agent_home_publication_status(uuid,uuid,uuid)'
]) f;
select ok(not has_table_privilege(r,'atum_private.agent_home_checkpoint_archives','SELECT,INSERT,UPDATE,DELETE'),
  'archive metadata has no direct grant for '||r)
from unnest(array['public','anon','authenticated','service_role']) r;

select * from finish();
rollback;
