-- Agent home 2.1 slice 1: manual Mac A -> Mac B -> Mac A, authority and erasure.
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

create function pg_temp.fence(p_epoch bigint,p_operation uuid,p_term_delta bigint default 0,p_lease uuid default null)
returns jsonb language sql as $fn$
  select jsonb_build_object('ownerUserId','@owner:authority.test','agentPrincipal',current_setting('h.agent'),
    'homeId',current_setting('h.home'),'homeEpoch',p_epoch,
    'executorTerm',(select generation+p_term_delta from atum_private.cloud_lease_generations where agent=current_setting('h.agent')::uuid),
    'leaseId',coalesce(p_lease,(select token from atum_private.matrix_executor_leases where agent=current_setting('h.agent')::uuid)),
    'leaseExpiresAtPlatform',(select floor(extract(epoch from expires_at)*1000)::bigint
      from atum_private.matrix_executor_leases where agent=current_setting('h.agent')::uuid),
    'operation',jsonb_build_object('kind','invocation','id',p_operation))
$fn$;

create function pg_temp.operation(p_executor uuid,p_event text) returns uuid language sql as $fn$
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,
      fence,state,expires_at,admission,lease_token)
  select '!home:test',p_event,current_setting('h.agent')::uuid,current_setting('h.owner')::uuid,p_executor,
    repeat('a',64),'OWNER',x.device,gen_random_uuid(),'dispatched',clock_timestamp()+interval '20 minutes','automatic',l.token
  from atum.matrix_executors x join atum_private.matrix_executor_leases l on l.executor=x.id
  where x.id=p_executor and l.agent=current_setting('h.agent')::uuid
  returning fence
$fn$;

create function pg_temp.key_id() returns text language sql as $fn$
  select k.key_id from atum_private.agent_home_placements p
  join atum_private.agent_home_mac_executor_keys k on k.device_service_id=p.location_device_service_id and k.status='active'
  where p.home_id=current_setting('h.home')::uuid
$fn$;

create temporary sequence home_replay_sequence;
create function pg_temp.replay() returns jsonb language plpgsql as $fn$
declare v_sequence bigint:=nextval('home_replay_sequence'); v_now bigint:=floor(extract(epoch from clock_timestamp())*1000)::bigint;
begin
  return jsonb_build_object('commandId',gen_random_uuid(),'sequence',v_sequence,'issuedAt',v_now-1000,
    'expiresAt',v_now+60000,'nonce',lpad(v_sequence::text,43,'A'));
end $fn$;

create function pg_temp.reserve(p_checkpoint uuid,p_revision bigint,p_operation uuid) returns jsonb language sql as $fn$
  select atum.agent_home_checkpoint_reserve(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
    jsonb_build_object('checkpointId',p_checkpoint,'expectedPlacementRevision',p_revision,
      'fence',pg_temp.fence((select home_epoch from atum_private.agent_home_placements where home_id=current_setting('h.home')::uuid),p_operation),
      'replay',pg_temp.replay(),'signerKeyId',pg_temp.key_id(),'signatureValid',true))
$fn$;

create function pg_temp.commit_checkpoint(p_checkpoint uuid,p_generation bigint,p_parent bigint,p_revision bigint,p_operation uuid,p_verified boolean default true)
returns jsonb language sql as $fn$
  select atum.agent_home_checkpoint_commit(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
    jsonb_build_object('checkpointId',p_checkpoint,'generation',p_generation,'parentGeneration',p_parent,
      'expectedHomeEpoch',(select home_epoch from atum_private.agent_home_placements where home_id=current_setting('h.home')::uuid),
      'expectedPlacementRevision',p_revision,'manifestSha256',repeat(substr(p_checkpoint::text,1,1),64),
      'uploadVerified',p_verified,
      'fence',pg_temp.fence((select home_epoch from atum_private.agent_home_placements where home_id=current_setting('h.home')::uuid),p_operation),
      'replay',pg_temp.replay(),'signerKeyId',pg_temp.key_id(),'signatureValid',true))
$fn$;

-- 0284 makes the ciphertext receipt a prerequisite of a verified commit. Keep this 0280 suite
-- runnable at its own migration while seeding the additive archive binding when 0284 is present.
create function pg_temp.store_archive(p_generation bigint) returns void language plpgsql as $fn$
declare binding jsonb; v_checkpoint uuid; v_device uuid;
begin
  if to_regprocedure('atum.agent_home_checkpoint_archive_upload_begin(uuid,uuid,uuid,bigint,uuid,bigint)') is null then return; end if;
  select checkpoint_id into v_checkpoint from atum_private.agent_home_checkpoints
    where home_id=current_setting('h.home')::uuid and generation=p_generation and state='reserved';
  select location_device_service_id into v_device from atum_private.agent_home_placements
    where home_id=current_setting('h.home')::uuid;
  binding:=atum.agent_home_checkpoint_archive_upload_begin(current_setting('h.owner')::uuid,
    current_setting('h.agent')::uuid,v_device,p_generation,v_checkpoint,128);
  perform atum.agent_home_checkpoint_archive_upload_complete(current_setting('h.owner')::uuid,
    current_setting('h.agent')::uuid,v_device,p_generation,v_checkpoint,
    (binding->>'uploadToken')::uuid,128,repeat('a',64));
end $fn$;

create function pg_temp.settle_publication(p_transaction text) returns void language plpgsql as $fn$
begin
  if to_regprocedure('atum.agent_home_publication_claim_one(uuid,text,integer)') is null then return; end if;
  execute 'update atum_private.agent_home_publication_outbox set state=''published'',event_id=''$0280-compat:home.test'',published_at=clock_timestamp() where transaction_id=$1'
    using p_transaction;
end $fn$;

create function pg_temp.request_move(p_move uuid,p_key uuid,p_device uuid,p_epoch bigint,p_revision bigint) returns jsonb language sql as $fn$
  select atum.agent_home_move_request(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
    jsonb_build_object('moveId',p_move,'idempotencyKey',p_key,'intent','manual',
      'target',jsonb_build_object('kind','mac','deviceServiceId',p_device),
      'expectedHomeEpoch',p_epoch,'expectedPlacementRevision',p_revision))
$fn$;

create function pg_temp.drain(p_move uuid,p_operation uuid) returns jsonb language sql as $fn$
  select atum.agent_home_move_drain_ack(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
    jsonb_build_object('moveId',p_move,'result','quiesced',
      'fence',pg_temp.fence((select home_epoch from atum_private.agent_home_placements where home_id=current_setting('h.home')::uuid),p_operation),
      'replay',pg_temp.replay(),'signerKeyId',pg_temp.key_id(),'signatureValid',true))
$fn$;

create function pg_temp.commit_move(p_move uuid,p_key uuid,p_epoch bigint,p_revision bigint) returns jsonb language sql as $fn$
  select atum.agent_home_move_commit(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
    jsonb_build_object('moveId',p_move,'idempotencyKey',p_key,
      'expectedHomeEpoch',p_epoch,'expectedPlacementRevision',p_revision))
$fn$;

-- Owner, agent and the Matrix owner ID used by the frozen 2.1 placement/fence shapes.
select set_config('h.owner',atum.matrix_resolve_principal('https://authority.test/','01JDRVCMPNXQ7R8S9T0V2W3X4Y')->>'principal',true);
select set_config('h.agent',atum.matrix_assign_agent(current_setting('h.owner')::uuid,'https://authority.test/',
  'home-agent','@home-agent:authority.test')::text,true);
select atum.matrix_human_user_record(current_setting('h.owner')::uuid,'https://authority.test/',
  '01JDRVCMPNXQ7R8S9T0V2W3X4Y','@owner:authority.test');

select set_config('h.executor_a','27700000-0000-4000-8000-00000000000a',true);
select set_config('h.executor_b','27700000-0000-4000-8000-00000000000b',true);
create temporary table home_begun on commit drop as
  select id,device_service,atum.matrix_local_executor_begin(current_setting('h.owner')::uuid,id,'enroll',
    current_setting('h.agent')::uuid,host) response
  from (values
    (current_setting('h.executor_a')::uuid,'27700000-0000-4000-8000-0000000000a1'::uuid,'MAC-A'),
    (current_setting('h.executor_b')::uuid,'27700000-0000-4000-8000-0000000000b1'::uuid,'MAC-B')) v(id,device_service,host);
select atum.matrix_executor_finish(current_setting('h.owner')::uuid,id,(response->>'operationId')::uuid,
  'Home'||right(id::text,1),clock_timestamp()+interval '30 minutes') from home_begun;

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at)
select device_service,current_setting('h.owner')::uuid,label,'26.6.2',identity_key,atum_private.key_id(identity_key),
  approval_key,atum_private.key_id(approval_key),'@owner:authority.test',response->>'deviceId',
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active',created_at
from home_begun join (values
  (current_setting('h.executor_a')::uuid,'Mac A',decode(repeat('11',91),'hex'),decode(repeat('12',91),'hex'),'2026-10-24T01:00:00Z'::timestamptz),
  (current_setting('h.executor_b')::uuid,'Mac B',decode(repeat('21',91),'hex'),decode(repeat('22',91),'hex'),'2026-10-24T01:01:00Z'::timestamptz)
) k(id,label,identity_key,approval_key,created_at) using(id);

select ok((select count(*)=2 from atum_private.agent_home_mac_executor_keys where status='active'),
  'device enrollment binds one active home executor key per Mac');
select ok((select bool_and(key_epoch=1 and retired_at is null) from atum_private.agent_home_mac_executor_keys),
  'bound Mac keys carry their enrollment epoch and active lifetime');

-- Mac A holds the existing short lease; lazy read creates the initial placement and backup-on policy.
select is(atum.matrix_executor_lease(current_setting('h.owner')::uuid,jsonb_build_object('operation','acquire',
  'executorId',current_setting('h.executor_a'),'protocol',2))->>'held','true','Mac A acquires the live executor lease');
select set_config('h.operation_a',pg_temp.operation(current_setting('h.executor_a')::uuid,'$home-a-1')::text,true);
select set_config('h.home',atum.matrix_agent_home_read(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid)->>'homeId',true);
select is((select location_kind||':'||location_device_service_id::text from atum_private.agent_home_placements
  where home_id=current_setting('h.home')::uuid),'mac:27700000-0000-4000-8000-0000000000a1','placement initializes from Mac A, not a client claim');
select is((select home_epoch::text||':'||placement_revision||':'||selected_generation||':'||rollback_floor_generation
  from atum_private.agent_home_placements where home_id=current_setting('h.home')::uuid),'1:1:1:1',
  'the initial epoch, placement revision, selected generation and rollback floor are explicit');
select ok((select backup_enabled from atum_private.agent_home_policies where agent_principal=current_setting('h.agent')::uuid),
  'per-agent backup defaults on');
select is((select fallback_order->0->'destination'->>'deviceServiceId' from atum_private.agent_home_policies
  where agent_principal=current_setting('h.agent')::uuid),'27700000-0000-4000-8000-0000000000a1',
  'the default fallback order contains the initial writable home');
select is((atum.matrix_agent_home_read(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid)->>'ownerUserId'),
  '@owner:authority.test','placement projects the platform-recorded Matrix owner ID');

-- Every protected kind shares the same accepted fence, and each rejects a stale epoch.
select is(atum.agent_home_authority_admit(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,kind,
    pg_temp.fence(1,current_setting('h.operation_a')::uuid),pg_temp.key_id(),true)->>'outcome','accepted',kind||' accepts current authority')
from unnest(array['work_admission','checkpoint','connector_effect','device_effect','matrix_publication']) kind;
select is(atum.agent_home_authority_admit(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,kind,
    pg_temp.fence(2,current_setting('h.operation_a')::uuid),pg_temp.key_id(),true)->>'reason','stale_home_epoch',kind||' refuses a stale/future home epoch')
from unnest(array['work_admission','checkpoint','connector_effect','device_effect','matrix_publication']) kind;
select is(atum.agent_home_authority_admit(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,'checkpoint',
  pg_temp.fence(1,current_setting('h.operation_a')::uuid,1),pg_temp.key_id(),true)->>'reason','stale_executor_term','the exact executor term is checked');
select is(atum.agent_home_authority_admit(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,'checkpoint',
  pg_temp.fence(1,current_setting('h.operation_a')::uuid,0,gen_random_uuid()),pg_temp.key_id(),true)->>'reason','wrong_lease','the exact lease ID is checked');
select is(atum.agent_home_authority_admit(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,'checkpoint',
  pg_temp.fence(1,current_setting('h.operation_a')::uuid),pg_temp.key_id(),false)->>'reason','bad_signature','a failed route signature is refused');
select is(atum.agent_home_authority_admit(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,'checkpoint',
  pg_temp.fence(1,current_setting('h.operation_a')::uuid),repeat('Z',43),true)->>'reason','unpinned_signer_key',
  'a valid signature verdict cannot be moved to an unpinned key');
select is(atum.agent_home_authority_admit(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,'work_admission',
  jsonb_set(pg_temp.fence(1,current_setting('h.operation_a')::uuid),'{operation,id}',to_jsonb(gen_random_uuid()::text)),pg_temp.key_id(),true)->>'reason',
  'wrong_operation','work admission still refuses an unbound invocation/job ID');

select set_config('h.checkpoint_failed','57700000-0000-4000-8000-000000000300',true);
select is(pg_temp.reserve(current_setting('h.checkpoint_failed')::uuid,1,current_setting('h.operation_a')::uuid)->>'generation','2',
  'a failed-upload checkpoint first reserves the next generation');
select is(pg_temp.commit_checkpoint(current_setting('h.checkpoint_failed')::uuid,2,1,1,
  current_setting('h.operation_a')::uuid,false)->>'outcome','verification_failed',
  'an unverified upload is recorded as verification_failed');
select is(pg_temp.err(format('select pg_temp.reserve(%L,1,%L)',current_setting('h.checkpoint_failed'),current_setting('h.operation_a'))),
  'PT409:agent_home_checkpoint_terminal','a failed checkpoint ID cannot masquerade as a fresh reservation');
select is((select selected_generation::text||':'||placement_revision from atum_private.agent_home_placements
  where home_id=current_setting('h.home')::uuid),'1:1','verification failure leaves the previous generation and revision selected');

-- A current leased Mac can checkpoint for a manual move without a live invocation. Platform time
-- expires an orphan after 15 minutes, and a restarted process can reserve the same generation.
select set_config('h.manual_operation',gen_random_uuid()::text,true);
select set_config('h.checkpoint_orphan','27700000-0000-4000-8000-000000000310',true);
select set_config('h.checkpoint_restarted','27700000-0000-4000-8000-000000000311',true);
select is(pg_temp.reserve(current_setting('h.checkpoint_orphan')::uuid,1,current_setting('h.manual_operation')::uuid)->>'outcome',
  'reserved','an idle leased Mac reserves without a current invocation row');
update atum_private.agent_home_checkpoints set reserved_at=clock_timestamp()-interval '16 minutes'
  where checkpoint_id=current_setting('h.checkpoint_orphan')::uuid;
select is(pg_temp.reserve(current_setting('h.checkpoint_restarted')::uuid,1,current_setting('h.manual_operation')::uuid)->>'outcome',
  'reserved','a crash-restarted Mac supersedes an expired orphan reservation');
select is((select state||':'||failure_reason from atum_private.agent_home_checkpoints
  where checkpoint_id=current_setting('h.checkpoint_orphan')::uuid),'failed:reservation_expired',
  'reservation expiry is decided from platform time after the 15-minute bound');

-- First leg: Mac A -> Mac B. A crash after the drain/checkpoint leaves a durable ready_to_commit move.
select set_config('h.move_ab','27700000-0000-4000-8000-000000000101',true);
select set_config('h.key_ab','27700000-0000-4000-8000-000000000201',true);
select is(pg_temp.request_move(current_setting('h.move_ab')::uuid,current_setting('h.key_ab')::uuid,
  '27700000-0000-4000-8000-0000000000b1',1,1)->>'outcome','requested','the owner requests Mac A to Mac B');
select is(pg_temp.request_move(current_setting('h.move_ab')::uuid,current_setting('h.key_ab')::uuid,
  '27700000-0000-4000-8000-0000000000b1',1,1)->>'outcome','replay','the identical request is idempotent');
select is(pg_temp.err(format('select pg_temp.request_move(%L,%L,%L,1,1)',
  current_setting('h.move_ab'),current_setting('h.key_ab'),'27700000-0000-4000-8000-0000000000a1')),
  'PT409:agent_home_idempotency_conflict','an idempotency key cannot be reused for another target');
select is(pg_temp.err(format('select atum.agent_home_move_request(%L,%L,%L::jsonb)',current_setting('h.owner'),
  current_setting('h.agent'),jsonb_build_object('moveId',gen_random_uuid(),'idempotencyKey',gen_random_uuid(),
    'intent','manual','target',jsonb_build_object('kind','cloud'),'expectedHomeEpoch',1,'expectedPlacementRevision',1)::text)),
  '22023:agent_home_cloud_out_of_scope','slice 1 refuses a cloud move target');
select is(pg_temp.drain(current_setting('h.move_ab')::uuid,current_setting('h.manual_operation')::uuid)->>'outcome','draining',
  'Mac A acknowledges a manual quiesced drain under its current lease without an invocation row');
select is((select state||':'||failure_reason from atum_private.agent_home_checkpoints
  where checkpoint_id=current_setting('h.checkpoint_restarted')::uuid),'failed:move_started',
  'a pre-drain reservation is failed instead of becoming the move checkpoint');
select is(atum.agent_home_authority_admit(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,kind,
  pg_temp.fence(1,current_setting('h.manual_operation')::uuid),pg_temp.key_id(),true)->>'reason','move_in_progress',
  kind||' is refused after drain acknowledgement')
from unnest(array['work_admission','connector_effect','device_effect']) kind;
select is(atum.agent_home_authority_admit(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,'checkpoint',
  pg_temp.fence(1,current_setting('h.operation_a')::uuid),pg_temp.key_id(),true)->>'reason','wrong_operation',
  'a checkpoint from another operation is refused while the move drains');
select is(atum.agent_home_authority_admit(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,'checkpoint',
  pg_temp.fence(1,current_setting('h.manual_operation')::uuid),pg_temp.key_id(),true)->>'outcome','accepted',
  'only the drain operation may checkpoint while the move drains');
select set_config('h.checkpoint_ab','27700000-0000-4000-8000-000000000301',true);
select is(pg_temp.reserve(current_setting('h.checkpoint_ab')::uuid,1,current_setting('h.manual_operation')::uuid)->>'generation','2',
  'checkpoint reservation is exactly selected generation plus one');
select is(pg_temp.reserve(current_setting('h.checkpoint_ab')::uuid,1,current_setting('h.manual_operation')::uuid)->>'replayed','true',
  'checkpoint reserve is idempotent');
select ok((select move_id=current_setting('h.move_ab')::uuid and reserved_at>=(select drain_acked_at from atum_private.agent_home_moves
  where move_id=current_setting('h.move_ab')::uuid) from atum_private.agent_home_checkpoints
  where checkpoint_id=current_setting('h.checkpoint_ab')::uuid),
  'the move checkpoint is explicitly bound to the move and reserved after drain acknowledgement');
select pg_temp.store_archive(2);
select is(pg_temp.commit_checkpoint(current_setting('h.checkpoint_ab')::uuid,2,1,1,current_setting('h.manual_operation')::uuid)->>'outcome',
  'committed','a verified upload commits checkpoint generation 2');
select is((select status from atum_private.agent_home_moves where move_id=current_setting('h.move_ab')::uuid),'ready_to_commit',
  'a crash after drain/checkpoint leaves a durable ready-to-commit move');
select is((select selected_generation::text||':'||placement_revision from atum_private.agent_home_placements
  where home_id=current_setting('h.home')::uuid),'2:2','checkpoint commit selects generation and advances placement revision once');
insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,generation,parent_generation,
  producing_home_epoch,expected_placement_revision,state)
values('27700000-0000-4000-8000-000000000312',current_setting('h.home')::uuid,current_setting('h.owner')::uuid,
  current_setting('h.agent')::uuid,3,2,1,2,'reserved');
select is(pg_temp.err(format('select pg_temp.commit_move(%L,%L,1,1)',current_setting('h.move_ab'),current_setting('h.key_ab'))),
  'PT409:agent_home_stale_cas','move commit refuses a stale placement revision');
update atum_private.device_services set state='revoked',revoked_at=clock_timestamp()
  where device_service_id='27700000-0000-4000-8000-0000000000b1';
select is(pg_temp.err(format('select pg_temp.commit_move(%L,%L,1,2)',current_setting('h.move_ab'),current_setting('h.key_ab'))),
  'PT409:agent_home_target_unavailable','move commit rechecks that the target device service remains active');
update atum_private.device_services set state='active',revoked_at=null
  where device_service_id='27700000-0000-4000-8000-0000000000b1';
select set_config('h.stale_fence',pg_temp.fence(1,current_setting('h.operation_a')::uuid)::text,true);
select is(pg_temp.commit_move(current_setting('h.move_ab')::uuid,current_setting('h.key_ab')::uuid,1,2)->>'outcome','committed',
  'a later process resumes and commits the drained move');
select is((select state||':'||failure_reason from atum_private.agent_home_checkpoints
  where checkpoint_id='27700000-0000-4000-8000-000000000312'),'failed:stale_epoch',
  'move commit fails every still-reserved checkpoint before the epoch changes');
select is(pg_temp.commit_move(current_setting('h.move_ab')::uuid,current_setting('h.key_ab')::uuid,1,2)->>'outcome','already_committed',
  'move commit is idempotent after a lost response');
select is(atum.agent_home_move_abort(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('moveId',current_setting('h.move_ab'),'idempotencyKey',current_setting('h.key_ab'),
    'expectedHomeEpoch',1,'expectedPlacementRevision',2,'reason','owner_cancelled'))->>'outcome','committed_epoch_preserved',
  'abort never rewinds a committed epoch');
select is((select location_kind||':'||location_device_service_id::text||':'||home_epoch||':'||placement_revision
  from atum_private.agent_home_placements where home_id=current_setting('h.home')::uuid),
  'mac:27700000-0000-4000-8000-0000000000b1:2:3','Mac B is authoritative at epoch 2 and revision 3');

-- Old Mac A cannot effect or publish after the epoch changes.
select is(atum.agent_home_authority_admit(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,'connector_effect',
  current_setting('h.stale_fence')::jsonb,pg_temp.key_id(),true)->>'reason','stale_home_epoch','the stale Mac A effect is refused');
select is(atum.agent_home_publication_enqueue(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('fence',current_setting('h.stale_fence')::jsonb,'expectedPlacementRevision',3,
    'moveSerializationRevision',3,'outboxId','27700000-0000-4000-8000-000000000401','roomId','!home:test',
    'transactionId','stale-a','payloadSha256',repeat('d',64)),pg_temp.key_id(),true)->>'reason','stale_authority',
  'the stale Mac A publication never enters the sendable outbox');
select is((select count(*)::integer from atum_private.agent_home_publication_outbox),0,
  'a refused stale publication leaves no outbox row');

-- Mac B takes the short lease, reports readiness with platform time, and can publish once fenced.
select atum.matrix_executor_lease(current_setting('h.owner')::uuid,jsonb_build_object('operation','release',
  'executorId',current_setting('h.executor_a'),'protocol',2,
  'leaseToken',(select token from atum_private.matrix_executor_leases where agent=current_setting('h.agent')::uuid)));
select is(atum.matrix_executor_lease(current_setting('h.owner')::uuid,jsonb_build_object('operation','acquire',
  'executorId',current_setting('h.executor_b'),'protocol',2))->>'held','true','Mac B acquires a fresh short lease');
select set_config('h.operation_b',pg_temp.operation(current_setting('h.executor_b')::uuid,'$home-b-1')::text,true);
select is(atum.agent_home_readiness_report(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('fence',pg_temp.fence(2,current_setting('h.operation_b')::uuid)-'operation','reportedAtLocal',1,
    'powerState','awake','checks',jsonb_build_object('homeAccessible',true,'runtimeUsable',true,'matrixIntakeWorking',true),
    'replay',pg_temp.replay(),'signerKeyId',pg_temp.key_id(),'signatureValid',true))->>'basis','authenticated_agent_service_readiness','Mac B readiness is authenticated');
select ok((select received_at_platform>to_timestamp(1) and last_ready_at_platform=received_at_platform
  from atum_private.agent_home_readiness where home_id=current_setting('h.home')::uuid and location_device_service_id='27700000-0000-4000-8000-0000000000b1'),
  'the platform, not the Mac clock, timestamps readiness');
select set_config('h.replay_probe',pg_temp.replay()::text,true);
select is(atum.agent_home_readiness_report(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('fence',pg_temp.fence(2,current_setting('h.operation_b')::uuid)-'operation','reportedAtLocal',2,
    'powerState','awake','checks',jsonb_build_object('homeAccessible',true,'runtimeUsable',true,'matrixIntakeWorking',true),
    'replay',current_setting('h.replay_probe')::jsonb,'signerKeyId',pg_temp.key_id(),'signatureValid',true))->>'basis',
  'authenticated_agent_service_readiness','a fresh signed executor nonce and sequence are admitted once');
select is(atum.agent_home_readiness_report(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('fence',pg_temp.fence(2,current_setting('h.operation_b')::uuid)-'operation','reportedAtLocal',2,
    'powerState','awake','checks',jsonb_build_object('homeAccessible',true,'runtimeUsable',true,'matrixIntakeWorking',true),
    'replay',current_setting('h.replay_probe')::jsonb,'signerKeyId',pg_temp.key_id(),'signatureValid',true))->>'reason',
  'replayed','a reused executor nonce, command or sequence is refused');
select is(atum.agent_home_readiness_report(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('fence',pg_temp.fence(2,current_setting('h.operation_b')::uuid)-'operation','reportedAtLocal',1,
    'powerState','awake','checks',jsonb_build_object('homeAccessible',true,'runtimeUsable',true,'matrixIntakeWorking',true),
    'replay',pg_temp.replay(),'signerKeyId',pg_temp.key_id(),'signatureValid',false))->>'reason','stale_authority',
  'readiness refuses a failed executor signature verdict');
select is(atum.agent_home_publication_enqueue(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('fence',pg_temp.fence(2,current_setting('h.operation_b')::uuid),'expectedPlacementRevision',3,
    'moveSerializationRevision',3,'outboxId','27700000-0000-4000-8000-000000000402','roomId','!home:test',
    'transactionId','current-b','payloadSha256',repeat('e',64)),pg_temp.key_id(),true)->>'state','queued',
  'current Mac B publication enters the server-side fenced outbox');
select pg_temp.settle_publication('current-b');
select is(atum.agent_home_restore(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('homeId',current_setting('h.home'),'sourceGeneration',2,'observedEraseEpoch',1))->>'browserSessionsOnRestore',
  'excluded','a current in-floor checkpoint restores without browser sessions');

-- Return leg: Mac B -> Mac A, preserving monotonic generations and epochs.
select set_config('h.move_ba','27700000-0000-4000-8000-000000000102',true);
select set_config('h.key_ba','27700000-0000-4000-8000-000000000202',true);
select is(pg_temp.request_move(current_setting('h.move_ba')::uuid,current_setting('h.key_ba')::uuid,
  '27700000-0000-4000-8000-0000000000a1',2,3)->>'outcome','requested','the owner requests the return to Mac A');
select is(atum.agent_home_move_drain_ack(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('moveId',current_setting('h.move_ba'),'result','quiesced',
    'fence',pg_temp.fence(1,current_setting('h.operation_a')::uuid),
    'replay',pg_temp.replay(),'signerKeyId',pg_temp.key_id(),'signatureValid',true))->>'reason','stale_home_epoch',
  'the old Mac A cannot acknowledge Mac B''s drain');
select is(pg_temp.drain(current_setting('h.move_ba')::uuid,current_setting('h.operation_b')::uuid)->>'outcome','draining',
  'Mac B acknowledges the return drain');
select set_config('h.checkpoint_ba','27700000-0000-4000-8000-000000000302',true);
select is(pg_temp.reserve(current_setting('h.checkpoint_ba')::uuid,3,current_setting('h.operation_b')::uuid)->>'generation','3',
  'the return checkpoint reserves generation 3');
select pg_temp.store_archive(3);
select is(pg_temp.commit_checkpoint(current_setting('h.checkpoint_ba')::uuid,3,2,3,current_setting('h.operation_b')::uuid)->>'outcome',
  'committed','the return checkpoint upload is verified and committed');
select is(pg_temp.commit_move(current_setting('h.move_ba')::uuid,current_setting('h.key_ba')::uuid,2,4)->>'outcome','committed',
  'the return move commits after its checkpoint');
select ok((select state='refused' and refusal_reason='stale_authority' or state='published'
  from atum_private.agent_home_publication_outbox where transaction_id='current-b'),
  'the legacy suite leaves no pending publication across move commit');
select is((select location_kind||':'||location_device_service_id::text||':'||home_epoch||':'||placement_revision||':'||selected_generation
  from atum_private.agent_home_placements where home_id=current_setting('h.home')::uuid),
  'mac:27700000-0000-4000-8000-0000000000a1:3:5:3','Mac A -> Mac B -> Mac A ends at epoch 3, revision 5, generation 3');

-- Abort and automatic manual supersession are durable CAS decisions.
select set_config('h.move_abort','27700000-0000-4000-8000-000000000103',true);
select set_config('h.key_abort','27700000-0000-4000-8000-000000000203',true);
select pg_temp.request_move(current_setting('h.move_abort')::uuid,current_setting('h.key_abort')::uuid,
  '27700000-0000-4000-8000-0000000000b1',3,5);
insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,generation,parent_generation,
  producing_home_epoch,expected_placement_revision,state)
values('27700000-0000-4000-8000-000000000313',current_setting('h.home')::uuid,current_setting('h.owner')::uuid,
  current_setting('h.agent')::uuid,4,3,3,5,'reserved');
select is(atum.agent_home_move_abort(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('moveId',current_setting('h.move_abort'),'idempotencyKey',current_setting('h.key_abort'),
    'expectedHomeEpoch',3,'expectedPlacementRevision',5,'reason','owner_cancelled'))->>'outcome','aborted','an uncommitted move aborts');
select is((select state||':'||failure_reason from atum_private.agent_home_checkpoints
  where checkpoint_id='27700000-0000-4000-8000-000000000313'),'failed:move_aborted',
  'move abort fails every outstanding reservation');
select is(atum.agent_home_move_abort(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('moveId',current_setting('h.move_abort'),'idempotencyKey',current_setting('h.key_abort'),
    'expectedHomeEpoch',3,'expectedPlacementRevision',5,'reason','owner_cancelled'))->>'outcome','already_aborted','abort replay is idempotent');
select set_config('h.move_old','27700000-0000-4000-8000-000000000104',true);
select set_config('h.move_new','27700000-0000-4000-8000-000000000105',true);
select pg_temp.request_move(current_setting('h.move_old')::uuid,'27700000-0000-4000-8000-000000000204',
  '27700000-0000-4000-8000-0000000000b1',3,5);
select is(pg_temp.request_move(current_setting('h.move_new')::uuid,'27700000-0000-4000-8000-000000000205',
  '27700000-0000-4000-8000-0000000000b1',3,5)->>'outcome','superseded_previous',
  'a newer manual intent supersedes an uncommitted manual move');
select is((select status from atum_private.agent_home_moves where move_id=current_setting('h.move_old')::uuid),'superseded',
  'the losing move remains immutable superseded history');
select is(atum.agent_home_move_supersede(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('winningMoveId',current_setting('h.move_new'),'supersededMoveId',current_setting('h.move_old'),
    'expectedHomeEpoch',3,'expectedPlacementRevision',5))->>'outcome','already_superseded',
  'explicit supersede acknowledgement replays the same winner');
select atum.agent_home_move_abort(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('moveId',current_setting('h.move_new'),'idempotencyKey','27700000-0000-4000-8000-000000000205',
    'expectedHomeEpoch',3,'expectedPlacementRevision',5,'reason','owner_cancelled'));

-- Slice 1 has no cloud drain/abort path, so a cloud source is refused explicitly.
update atum_private.agent_home_placements set location_kind='cloud',location_device_service_id=null
  where home_id=current_setting('h.home')::uuid;
select is(pg_temp.err(format('select pg_temp.request_move(%L,%L,%L,3,5)',gen_random_uuid(),gen_random_uuid(),
  '27700000-0000-4000-8000-0000000000b1')),'22023:agent_home_cloud_source_out_of_scope',
  'slice 1 refuses a cloud source with its own domain error');
update atum_private.agent_home_placements set location_kind='mac',
  location_device_service_id='27700000-0000-4000-8000-0000000000a1'
  where home_id=current_setting('h.home')::uuid;

-- Erasure creates the durable home tombstone and blocks restore, checkpoint and future work.
select set_config('h.erasure','27700000-0000-4000-8000-000000000501',true);
select is(atum.agent_home_erase(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('erasureId',current_setting('h.erasure'),'homeId',current_setting('h.home'),
    'expectedPlacementRevision',5,'locations',jsonb_build_array(
      jsonb_build_object('kind','mac','deviceServiceId','27700000-0000-4000-8000-0000000000a1'),
      jsonb_build_object('kind','mac','deviceServiceId','27700000-0000-4000-8000-0000000000b1'))))->>'status',
  'pending_offline','an offline location remains deletion-pending in the tombstone');
select is((select state||':'||erase_epoch from atum_private.agent_home_placements where home_id=current_setting('h.home')::uuid),
  'erased:2','placement is terminally erased under erase epoch 2');
select is(atum.agent_home_erase(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,
  jsonb_build_object('erasureId',current_setting('h.erasure'),'homeId',current_setting('h.home'),
    'expectedPlacementRevision',5,'locations',jsonb_build_array(
      jsonb_build_object('kind','mac','deviceServiceId','27700000-0000-4000-8000-0000000000a1'),
      jsonb_build_object('kind','mac','deviceServiceId','27700000-0000-4000-8000-0000000000b1'))))->>'eraseEpoch','2',
  'erase replays the durable tombstone');
select is(pg_temp.err(format('select atum.agent_home_restore(%L,%L,%L::jsonb)',current_setting('h.owner'),current_setting('h.agent'),
  jsonb_build_object('homeId',current_setting('h.home'),'sourceGeneration',3,'observedEraseEpoch',2)::text)),
  '42501:agent_home_tombstoned','a tombstoned home cannot be restored');
select is(atum.agent_home_authority_admit(current_setting('h.owner')::uuid,current_setting('h.agent')::uuid,'device_effect',
  pg_temp.fence(3,current_setting('h.operation_b')::uuid),pg_temp.key_id(),true)->>'outcome','refused','a tombstoned home cannot admit effects');
select is(pg_temp.reserve('67700000-0000-4000-8000-000000000399',5,current_setting('h.operation_b')::uuid)->>'outcome',
  'refused','a tombstoned home cannot reserve another checkpoint');
select is(pg_temp.err(format('select atum.matrix_agent_home_read(%L,%L)',current_setting('h.owner'),current_setting('h.agent'))),
  '42501:agent_home_tombstoned','a tombstoned home is not resurrected by placement read');

-- All exposed decision functions are service-role-only. Internal helpers and tables remain private even to service_role.
select set_config('h.auth_probe',format('select atum.matrix_agent_home_read(%L,%L)',current_setting('h.owner'),current_setting('h.agent')),true);
set local role authenticated;
select is(pg_temp.err(current_setting('h.auth_probe')),'42501:permission denied for function matrix_agent_home_read',
  'authenticated cannot execute an agent-home authority RPC');
reset role;
select ok(has_function_privilege('service_role',f,'EXECUTE')
    and not has_function_privilege('anon',f,'EXECUTE')
    and not has_function_privilege('authenticated',f,'EXECUTE')
    and not has_function_privilege('public',f,'EXECUTE'),f||' is service-role only')
from unnest(array[
  'atum.matrix_agent_home_read(uuid,uuid)',
  'atum.agent_home_move_request(uuid,uuid,jsonb)',
  'atum.agent_home_move_drain_ack(uuid,uuid,jsonb)',
  'atum.agent_home_move_commit(uuid,uuid,jsonb)',
  'atum.agent_home_move_abort(uuid,uuid,jsonb)',
  'atum.agent_home_move_supersede(uuid,uuid,jsonb)',
  'atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean)',
  'atum.agent_home_checkpoint_reserve(uuid,uuid,jsonb)',
  'atum.agent_home_checkpoint_commit(uuid,uuid,jsonb)',
  'atum.agent_home_readiness_report(uuid,uuid,jsonb)',
  'atum.agent_home_restore(uuid,uuid,jsonb)',
  'atum.agent_home_erase(uuid,uuid,jsonb)',
  'atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean)',
  'atum.agent_home_mac_executor_key(uuid,uuid,text)'
]) f;
select ok(not has_function_privilege(r,f,'EXECUTE'),f||' is private to '||r)
from unnest(array['public','anon','authenticated','service_role']) r cross join unnest(array[
  'atum_private.agent_home_ensure(uuid,uuid)',
  'atum_private.agent_home_current_executor(uuid,uuid)',
  'atum_private.agent_home_replay_admit(uuid,text,jsonb)',
  'atum_private.agent_home_placement_json(atum_private.agent_home_placements)'
]) f;
select ok(not has_table_privilege(r,t,'SELECT,INSERT,UPDATE,DELETE'),t||' has no direct grant for '||r)
from unnest(array['public','anon','authenticated','service_role']) r cross join unnest(array[
  'atum_private.agent_home_placements','atum_private.agent_home_moves','atum_private.agent_home_checkpoints',
  'atum_private.agent_home_tombstones','atum_private.agent_home_publication_outbox','atum_private.agent_home_executor_replays'
]) t;

select * from finish();
rollback;
