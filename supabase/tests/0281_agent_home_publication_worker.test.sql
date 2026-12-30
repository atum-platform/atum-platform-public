-- Agent home 2.1 publication worker: leases, epoch recheck, exact Matrix txn and receipts.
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

select set_config('p.owner',atum.matrix_resolve_principal('https://publication.test/','OWNER')->>'principal',true);
select set_config('p.agent',atum.matrix_assign_agent(current_setting('p.owner')::uuid,'https://publication.test/',
  'agent','@agent:publication.test')::text,true);
select atum.matrix_human_user_record(current_setting('p.owner')::uuid,'https://publication.test/',
  'OWNER','@owner:publication.test');
select set_config('p.home','28100000-0000-4000-8000-000000000001',true);
select set_config('p.executor','28100000-0000-4000-8000-000000000002',true);
select set_config('p.operation','28100000-0000-4000-8000-000000000003',true);
select set_config('p.device','28100000-0000-4000-8000-000000000005',true);
select set_config('p.executor_lease','28100000-0000-4000-8000-000000000006',true);

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('p.device')::uuid,current_setting('p.owner')::uuid,'Publication Mac','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:publication.test','PUB-TEST','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,
  array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('31',91),'hex'),decode(repeat('32',91),'hex'))) keys(identity_key,approval_key);
select set_config('p.signer',(select identity_key_id from atum_private.device_services
  where device_service_id=current_setting('p.device')::uuid),true);

insert into atum.matrix_executors(id,owner,device,session_id,operation_id,state,expires_at,agent,kind)
values(current_setting('p.executor')::uuid,current_setting('p.owner')::uuid,'PUB-TEST','PUBSESSION',gen_random_uuid(),
  'active',clock_timestamp()+interval '1 hour',current_setting('p.agent')::uuid,'local');
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,
  fence,state,expires_at,transaction_id)
values('!publication:test','$source',current_setting('p.agent')::uuid,current_setting('p.owner')::uuid,
  current_setting('p.executor')::uuid,repeat('a',64),'OWNER','PUB-TEST',current_setting('p.operation')::uuid,
  'completed',clock_timestamp()+interval '1 hour',gen_random_uuid());
insert into atum_private.cloud_lease_generations(agent,generation)
values(current_setting('p.agent')::uuid,1);
insert into atum_private.matrix_executor_leases(agent,owner,executor,device,acquired_at,expires_at,token)
values(current_setting('p.agent')::uuid,current_setting('p.owner')::uuid,current_setting('p.executor')::uuid,
  'PUB-TEST',clock_timestamp(),clock_timestamp()+interval '1 hour',current_setting('p.executor_lease')::uuid);
insert into atum_private.agent_home_policies(agent_principal,owner_principal)
values(current_setting('p.agent')::uuid,current_setting('p.owner')::uuid);
insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,
  location_device_service_id,home_epoch,placement_revision,selected_generation,rollback_floor_generation)
values(current_setting('p.home')::uuid,current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,
  'mac',current_setting('p.device')::uuid,4,9,1,1);
insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,generation,
  producing_home_epoch,expected_placement_revision,manifest_sha256,upload_verified,state,committed_at)
values('28100000-0000-4000-8000-000000000004',current_setting('p.home')::uuid,current_setting('p.owner')::uuid,
  current_setting('p.agent')::uuid,1,4,9,repeat('0',64),true,'genesis',clock_timestamp());

create function pg_temp.add_publication(p_id uuid,p_tx text,p_epoch bigint default 4,p_revision bigint default 9,
  p_operation uuid default null,p_part_index integer default 0,p_part_count integer default 1)
returns void language plpgsql as $fn$
declare v_payload bytea:=convert_to('{"msgtype":"m.text","body":"worker payload"}','UTF8');
begin
  insert into atum_private.agent_home_publication_outbox(outbox_id,home_id,owner_principal,agent_principal,
    home_epoch,executor_term,lease_id,operation_kind,operation_id,placement_revision,room_id,transaction_id,payload_sha256,
    part_index,part_count,signer_key_id)
  values(p_id,current_setting('p.home')::uuid,current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,
    p_epoch,1,current_setting('p.executor_lease')::uuid,'invocation',coalesce(p_operation,p_id),
    p_revision,'!publication:test',p_tx,encode(extensions.digest(v_payload,'sha256'),'hex'),p_part_index,p_part_count,
    current_setting('p.signer'));
  insert into atum_private.agent_home_publication_payloads(outbox_id,event_type,payload_bytes,payload_sha256)
  values(p_id,'m.room.message',v_payload,encode(extensions.digest(v_payload,'sha256'),'hex'));
end $fn$;

select matches(pg_temp.err($$insert into atum_private.agent_home_publication_payloads(outbox_id,event_type,payload_bytes,payload_sha256)
  values('28100000-0000-4000-8000-000000000099','m.room.message','{}'::bytea,repeat('f',64))$$),
  '^23514:.*agent_home_publication_payloads_check',
  'payload bytes must match the fenced SHA-256 before any row can be stored');

select pg_temp.add_publication('28100000-0000-4000-8000-000000000010','txn-success',4,9,
  current_setting('p.operation')::uuid);
select set_config('p.claim1',atum.agent_home_publication_claim('worker-a',8,45)::text,true);
select is((current_setting('p.claim1')::jsonb#>>'{rows,0,transactionId}'),'txn-success',
  'claim returns the exact durable Matrix transaction id');
select is((select state from atum_private.agent_home_publication_outbox
  where outbox_id='28100000-0000-4000-8000-000000000010'),'admitted','claim advances queued to admitted');
select ok((select lease_token is not null and lease_owner='worker-a' and lease_expires_at>clock_timestamp()
  from atum_private.agent_home_publication_outbox where outbox_id='28100000-0000-4000-8000-000000000010'),
  'claim owns a short complete lease tuple');
select is(jsonb_array_length(atum.agent_home_publication_claim('worker-b',8,45)->'rows'),0,
  'a second worker cannot overlap the active publisher session for one home');
select is((select device_id from atum_private.agent_home_publication_publishers
  where agent_principal=current_setting('p.agent')::uuid),'PUB-TEST',
  'claim pins and reuses the existing agent Matrix device for publisher dedupe');
select set_config('p.lease1',(current_setting('p.claim1')::jsonb#>>'{rows,0,leaseToken}'),true);
select set_config('p.send1',atum.agent_home_publication_lease('28100000-0000-4000-8000-000000000010',
  'worker-a',current_setting('p.lease1')::uuid,45)::text,true);
select is(current_setting('p.send1')::jsonb->>'outcome','sending',
  'the final lease recheck serializes admitted to sending');
select is(convert_from(decode(current_setting('p.send1')::jsonb->>'payloadBase64','base64'),'UTF8'),
  '{"msgtype":"m.text","body":"worker payload"}','the worker receives the exact hashed Matrix event bytes');
select is(atum.agent_home_publication_complete('28100000-0000-4000-8000-000000000010','worker-a',
  current_setting('p.lease1')::uuid,'$published:publication.test')->>'outcome','published',
  'a Matrix event receipt completes the leased row');
select is((select state||':'||event_id from atum_private.agent_home_publication_outbox
  where outbox_id='28100000-0000-4000-8000-000000000010'),'published:$published:publication.test',
  'published state retains the one Matrix event id');
select is((select published_event from atum.matrix_invocations where fence=current_setting('p.operation')::uuid),
  '$published:publication.test','completion records the event on the invocation ledger too');
select is((select count(*) from atum_private.agent_home_publication_payloads
  where outbox_id='28100000-0000-4000-8000-000000000010'),0::bigint,
  'published rows erase their payload bytes');
select is(jsonb_array_length(atum.agent_home_publication_claim('worker-b',8,45)->'rows'),0,
  'a published row is never claimable again');

select set_config('p.operation_parts','28100000-0000-4000-8000-000000000011',true);
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,
  fence,state,expires_at,transaction_id)
values('!publication:test','$parts',current_setting('p.agent')::uuid,current_setting('p.owner')::uuid,
  current_setting('p.executor')::uuid,repeat('b',64),'OWNER','PUB-TEST',current_setting('p.operation_parts')::uuid,
  'completed',clock_timestamp()+interval '1 hour',gen_random_uuid());
select pg_temp.add_publication('28100000-0000-4000-8000-000000000012','txn-part-0',4,9,
  current_setting('p.operation_parts')::uuid,0,2);
select pg_temp.add_publication('28100000-0000-4000-8000-000000000013','txn-part-1',4,9,
  current_setting('p.operation_parts')::uuid,1,2);
select set_config('p.parts_claim',atum.agent_home_publication_claim('worker-parts',8,45)::text,true);
select set_config('p.part0_lease',(select row->>'leaseToken' from jsonb_array_elements(current_setting('p.parts_claim')::jsonb->'rows') row
  where row->>'outboxId'='28100000-0000-4000-8000-000000000012'),true);
select set_config('p.part1_lease',(select row->>'leaseToken' from jsonb_array_elements(current_setting('p.parts_claim')::jsonb->'rows') row
  where row->>'outboxId'='28100000-0000-4000-8000-000000000013'),true);
select atum.agent_home_publication_lease('28100000-0000-4000-8000-000000000012','worker-parts',
  current_setting('p.part0_lease')::uuid,45);
select atum.agent_home_publication_lease('28100000-0000-4000-8000-000000000013','worker-parts',
  current_setting('p.part1_lease')::uuid,45);
select atum.agent_home_publication_complete('28100000-0000-4000-8000-000000000013','worker-parts',
  current_setting('p.part1_lease')::uuid,'$final-part:publication.test');
select is((select published_event from atum.matrix_invocations where fence=current_setting('p.operation_parts')::uuid),null,
  'a final part does not complete the operation while an earlier part is pending');
select atum.agent_home_publication_complete('28100000-0000-4000-8000-000000000012','worker-parts',
  current_setting('p.part0_lease')::uuid,'$first-part:publication.test');
select is((select published_event from atum.matrix_invocations where fence=current_setting('p.operation_parts')::uuid),
  '$final-part:publication.test','the last completing worker records the declared final part event');

select set_config('p.operation_pending','28100000-0000-4000-8000-000000000014',true);
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,
  fence,state,expires_at,transaction_id)
values('!publication:test','$pending',current_setting('p.agent')::uuid,current_setting('p.owner')::uuid,
  current_setting('p.executor')::uuid,repeat('c',64),'OWNER','PUB-TEST',current_setting('p.operation_pending')::uuid,
  'dispatched',clock_timestamp()+interval '1 hour',gen_random_uuid());
select pg_temp.add_publication('28100000-0000-4000-8000-000000000015','txn-pending-receipt',4,9,
  current_setting('p.operation_pending')::uuid);
select set_config('p.pending_claim',atum.agent_home_publication_claim('worker-pending',8,45)::text,true);
select set_config('p.pending_lease',(select row->>'leaseToken'
  from jsonb_array_elements(current_setting('p.pending_claim')::jsonb->'rows') row
  where row->>'outboxId'='28100000-0000-4000-8000-000000000015'),true);
select atum.agent_home_publication_lease('28100000-0000-4000-8000-000000000015','worker-pending',
  current_setting('p.pending_lease')::uuid,45);
select is(atum.agent_home_publication_complete('28100000-0000-4000-8000-000000000015','worker-pending',
  current_setting('p.pending_lease')::uuid,'$pending-receipt:publication.test')->>'outcome','published',
  'complete durably publishes before an operation is completed');
select is((select published_event from atum.matrix_invocations where fence=current_setting('p.operation_pending')::uuid),null,
  'an incomplete invocation leaves its publication receipt pending without raising');
update atum.matrix_invocations set state='completed' where fence=current_setting('p.operation_pending')::uuid;
select is(atum.agent_home_publication_receipts_sweep(64)->>'completed','1',
  'the worker sweep writes a pending receipt after the invocation completes');
select is((select published_event from atum.matrix_invocations where fence=current_setting('p.operation_pending')::uuid),
  '$pending-receipt:publication.test','the delayed receipt names the published event');

select set_config('p.operation_inconsistent','28100000-0000-4000-8000-000000000016',true);
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,
  fence,state,expires_at,transaction_id)
values('!publication:test','$inconsistent',current_setting('p.agent')::uuid,current_setting('p.owner')::uuid,
  current_setting('p.executor')::uuid,repeat('d',64),'OWNER','PUB-TEST',current_setting('p.operation_inconsistent')::uuid,
  'completed',clock_timestamp()+interval '1 hour',gen_random_uuid());
select pg_temp.add_publication('28100000-0000-4000-8000-000000000017','txn-inconsistent-0',4,9,
  current_setting('p.operation_inconsistent')::uuid,0,2);
select pg_temp.add_publication('28100000-0000-4000-8000-000000000018','txn-inconsistent-1',4,9,
  current_setting('p.operation_inconsistent')::uuid,1,3);
select set_config('p.inconsistent_claim',atum.agent_home_publication_claim('worker-inconsistent',8,45)::text,true);
select set_config('p.inconsistent_lease0',(select row->>'leaseToken'
  from jsonb_array_elements(current_setting('p.inconsistent_claim')::jsonb->'rows') row
  where row->>'outboxId'='28100000-0000-4000-8000-000000000017'),true);
select set_config('p.inconsistent_lease1',(select row->>'leaseToken'
  from jsonb_array_elements(current_setting('p.inconsistent_claim')::jsonb->'rows') row
  where row->>'outboxId'='28100000-0000-4000-8000-000000000018'),true);
select atum.agent_home_publication_lease('28100000-0000-4000-8000-000000000017','worker-inconsistent',
  current_setting('p.inconsistent_lease0')::uuid,45);
select atum.agent_home_publication_lease('28100000-0000-4000-8000-000000000018','worker-inconsistent',
  current_setting('p.inconsistent_lease1')::uuid,45);
select atum.agent_home_publication_complete('28100000-0000-4000-8000-000000000017','worker-inconsistent',
  current_setting('p.inconsistent_lease0')::uuid,'$inconsistent-0:publication.test');
select atum.agent_home_publication_complete('28100000-0000-4000-8000-000000000018','worker-inconsistent',
  current_setting('p.inconsistent_lease1')::uuid,'$inconsistent-1:publication.test');
select is((select published_event from atum.matrix_invocations where fence=current_setting('p.operation_inconsistent')::uuid),null,
  'inconsistent part counts never create an operation receipt');

select set_config('p.operation_partial','28100000-0000-4000-8000-000000000019',true);
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,
  fence,state,expires_at,transaction_id)
values('!publication:test','$partial',current_setting('p.agent')::uuid,current_setting('p.owner')::uuid,
  current_setting('p.executor')::uuid,repeat('e',64),'OWNER','PUB-TEST',current_setting('p.operation_partial')::uuid,
  'completed',clock_timestamp()+interval '1 hour',gen_random_uuid());
select pg_temp.add_publication('28100000-0000-4000-8000-000000000021','txn-partial-0',4,9,
  current_setting('p.operation_partial')::uuid,0,2);
select pg_temp.add_publication('28100000-0000-4000-8000-000000000022','txn-partial-1',4,9,
  current_setting('p.operation_partial')::uuid,1,2);
select set_config('p.partial_claim',atum.agent_home_publication_claim('worker-partial',8,45)::text,true);
select set_config('p.partial_lease0',(select row->>'leaseToken'
  from jsonb_array_elements(current_setting('p.partial_claim')::jsonb->'rows') row
  where row->>'outboxId'='28100000-0000-4000-8000-000000000021'),true);
select set_config('p.partial_lease1',(select row->>'leaseToken'
  from jsonb_array_elements(current_setting('p.partial_claim')::jsonb->'rows') row
  where row->>'outboxId'='28100000-0000-4000-8000-000000000022'),true);
select atum.agent_home_publication_lease('28100000-0000-4000-8000-000000000021','worker-partial',
  current_setting('p.partial_lease0')::uuid,45);
select atum.agent_home_publication_lease('28100000-0000-4000-8000-000000000022','worker-partial',
  current_setting('p.partial_lease1')::uuid,45);
select atum.agent_home_publication_complete('28100000-0000-4000-8000-000000000021','worker-partial',
  current_setting('p.partial_lease0')::uuid,'$partial-0:publication.test');
select is(atum.agent_home_publication_fail('28100000-0000-4000-8000-000000000022','worker-partial',
  current_setting('p.partial_lease1')::uuid,'permanent')->>'outcome','partial',
  'a permanent multipart refusal marks the unsent remainder partial');
select is((select string_agg(state,',' order by part_index) from atum_private.agent_home_publication_outbox
  where operation_id=current_setting('p.operation_partial')::uuid),'published,partial',
  'already-published parts remain while the remainder is terminal partial');
select is((select published_event from atum.matrix_invocations where fence=current_setting('p.operation_partial')::uuid),null,
  'a partial operation never writes a completed receipt');
select is((select count(*) from atum_private.agent_home_publication_payloads payload
  join atum_private.agent_home_publication_outbox outbox using(outbox_id)
  where outbox.operation_id=current_setting('p.operation_partial')::uuid),0::bigint,
  'published and partial rows retain no payload bytes');

select pg_temp.add_publication('28100000-0000-4000-8000-000000000020','txn-retry');
select set_config('p.claim2',atum.agent_home_publication_claim('worker-a',8,45)::text,true);
select set_config('p.lease2',(current_setting('p.claim2')::jsonb#>>'{rows,0,leaseToken}'),true);
select is(atum.agent_home_publication_lease('28100000-0000-4000-8000-000000000020','worker-a',
  current_setting('p.lease2')::uuid,45)->>'outcome','sending','retry fixture reaches sending');
select is(atum.agent_home_publication_fail('28100000-0000-4000-8000-000000000020','worker-a',
  current_setting('p.lease2')::uuid,'retry')->>'outcome','retry_scheduled','a retryable Matrix failure releases the lease');
select is((select state||':'||transaction_id||':'||(lease_token is null)::text from atum_private.agent_home_publication_outbox
  where outbox_id='28100000-0000-4000-8000-000000000020'),'sending:txn-retry:true',
  'crash/network retry preserves sending state and the identical txnId');
update atum_private.agent_home_publication_outbox set next_attempt_at=clock_timestamp()-interval '1 second'
  where outbox_id='28100000-0000-4000-8000-000000000020';
select set_config('p.claim3',atum.agent_home_publication_claim('worker-b',8,45)::text,true);
select is((current_setting('p.claim3')::jsonb#>>'{rows,0,transactionId}'),'txn-retry',
  'an expired sending lease is reclaimed with the same Matrix txnId');
select isnt((current_setting('p.claim3')::jsonb#>>'{rows,0,leaseToken}'),current_setting('p.lease2'),
  'reclaim mints a distinct worker lease token');
select is(atum.agent_home_publication_fail('28100000-0000-4000-8000-000000000020','worker-b',
  (current_setting('p.claim3')::jsonb#>>'{rows,0,leaseToken}')::uuid,'permanent')->>'reason','matrix_error',
  'a deterministic Matrix refusal becomes terminal without an event id');
select is((select count(*) from atum_private.agent_home_publication_payloads
  where outbox_id='28100000-0000-4000-8000-000000000020'),0::bigint,
  'a permanent refusal erases payload bytes');

select pg_temp.add_publication('28100000-0000-4000-8000-000000000023','txn-age-cap');
update atum_private.agent_home_publication_outbox set state='sending',attempt_count=3,
  created_at=clock_timestamp()-interval '61 minutes',next_attempt_at=clock_timestamp()-interval '1 second'
  where outbox_id='28100000-0000-4000-8000-000000000023';
select is(jsonb_array_length(atum.agent_home_publication_claim('worker-age',8,45)->'rows'),0,
  'a sending row beyond the age cap is not leased again');
select is((select state||':'||refusal_reason from atum_private.agent_home_publication_outbox
  where outbox_id='28100000-0000-4000-8000-000000000023'),'uncertain:effect_unknown',
  'only the sixty-minute age cap makes a sending row terminal uncertain');
select is((select count(*) from atum_private.agent_home_publication_payloads
  where outbox_id='28100000-0000-4000-8000-000000000023'),0::bigint,
  'age-cap terminalization erases payload bytes');

select pg_temp.add_publication('28100000-0000-4000-8000-000000000024','txn-attempt-cap');
update atum_private.agent_home_publication_outbox set attempt_count=12
  where outbox_id='28100000-0000-4000-8000-000000000024';
select is(jsonb_array_length(atum.agent_home_publication_claim('worker-cap',8,45)->'rows'),0,
  'the attempt cap stops an admitted retry loop');
select is((select state from atum_private.agent_home_publication_outbox
  where outbox_id='28100000-0000-4000-8000-000000000024'),'refused',
  'attempt-capped unsent work is terminal refused');

select pg_temp.add_publication('28100000-0000-4000-8000-000000000025','txn-ttl');
update atum_private.agent_home_publication_outbox set created_at=clock_timestamp()-interval '25 hours'
  where outbox_id='28100000-0000-4000-8000-000000000025';
select is(jsonb_array_length(atum.agent_home_publication_claim('worker-ttl',8,45)->'rows'),0,
  'queued work beyond twenty-four hours is not leased');
select is((select state from atum_private.agent_home_publication_outbox
  where outbox_id='28100000-0000-4000-8000-000000000025'),'refused',
  'the queued-row TTL terminalizes old work');

select pg_temp.add_publication('28100000-0000-4000-8000-000000000026','txn-key-rotation');
select set_config('p.key_claim',atum.agent_home_publication_claim('worker-key',8,45)::text,true);
update atum_private.agent_home_mac_executor_keys set status='retired',retired_at=clock_timestamp()
  where device_service_id=current_setting('p.device')::uuid and key_id=current_setting('p.signer');
select is(atum.agent_home_publication_lease('28100000-0000-4000-8000-000000000026','worker-key',
  (current_setting('p.key_claim')::jsonb#>>'{rows,0,leaseToken}')::uuid,45)->>'reason','stale_authority',
  'the pre-send lease refuses a revoked or rotated Mac signing key');
update atum_private.agent_home_mac_executor_keys set status='active',retired_at=null
  where device_service_id=current_setting('p.device')::uuid and key_id=current_setting('p.signer');

select pg_temp.add_publication('28100000-0000-4000-8000-000000000027','txn-erase-race');
select set_config('p.erase_claim',atum.agent_home_publication_claim('worker-erase',8,45)::text,true);
select set_config('p.erase_lease',(current_setting('p.erase_claim')::jsonb#>>'{rows,0,leaseToken}'),true);
select atum.agent_home_publication_lease('28100000-0000-4000-8000-000000000027','worker-erase',
  current_setting('p.erase_lease')::uuid,45);
select is(pg_temp.err(format(
  'select atum.agent_home_erase(%L::uuid,%L::uuid,%L::jsonb)',current_setting('p.owner'),current_setting('p.agent'),
  jsonb_build_object('erasureId','28100000-0000-4000-8000-000000000028','homeId',current_setting('p.home')::uuid,
    'expectedPlacementRevision',9,'locations',jsonb_build_array(jsonb_build_object(
      'kind','mac','deviceServiceId',current_setting('p.device')::uuid)))::text)),
  'PT409:agent_home_publication_in_flight',
  'erase refuses with the retryable in-flight code while a sending lease is live');
select atum.agent_home_publication_fail('28100000-0000-4000-8000-000000000027','worker-erase',
  current_setting('p.erase_lease')::uuid,'permanent');

select pg_temp.add_publication('28100000-0000-4000-8000-000000000030','txn-stale',3,9);
select is(jsonb_array_length(atum.agent_home_publication_claim('worker-a',8,45)->'rows'),0,
  'claim emits no lease for a stale epoch');
select is((select state||':'||refusal_reason from atum_private.agent_home_publication_outbox
  where outbox_id='28100000-0000-4000-8000-000000000030'),'refused:stale_authority',
  'a queued stale-epoch row fails closed');

insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,generation,
  parent_generation,producing_home_epoch,expected_placement_revision,state)
values('28100000-0000-4000-8000-000000000041',current_setting('p.home')::uuid,
  current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,2,1,4,9,'reserved');
select set_config('p.operation_checkpoint','28100000-0000-4000-8000-000000000044',true);
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,
  fence,state,expires_at,transaction_id)
values('!publication:test','$checkpoint-publication',current_setting('p.agent')::uuid,current_setting('p.owner')::uuid,
  current_setting('p.executor')::uuid,repeat('f',64),'OWNER','PUB-TEST',current_setting('p.operation_checkpoint')::uuid,
  'completed',clock_timestamp()+interval '1 hour',gen_random_uuid());
select set_config('p.fence',jsonb_build_object(
  'ownerUserId','@owner:publication.test','agentPrincipal',current_setting('p.agent')::uuid,
  'homeId',current_setting('p.home')::uuid,'homeEpoch',4,'executorTerm',1,
  'leaseId',current_setting('p.executor_lease')::uuid,
  'leaseExpiresAtPlatform',floor(extract(epoch from (select expires_at from atum_private.matrix_executor_leases
    where agent=current_setting('p.agent')::uuid))*1000)::bigint,
  'operation',jsonb_build_object('kind','invocation','id',current_setting('p.operation_checkpoint')::uuid)
)::text,true);
select set_config('p.payload64',encode(convert_to('{"msgtype":"m.text","body":"worker payload"}','UTF8'),'base64'),true);
select is(atum.agent_home_publication_enqueue(
  current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,
  jsonb_build_object('fence',current_setting('p.fence')::jsonb,'expectedPlacementRevision',9,
    'moveSerializationRevision',9,'outboxId','28100000-0000-4000-8000-000000000040',
    'roomId','!publication:test','transactionId','txn-final-recheck',
    'payloadSha256',encode(extensions.digest(decode(current_setting('p.payload64'),'base64'),'sha256'),'hex'),
    'replay',jsonb_build_object('commandId','28100000-0000-4000-8000-000000000042','sequence',42,
      'issuedAt',floor(extract(epoch from clock_timestamp())*1000)::bigint,
      'expiresAt',floor(extract(epoch from clock_timestamp()+interval '5 minutes')*1000)::bigint,
      'nonce',repeat('Q',43))),
  current_setting('p.signer'),true,'m.room.message',current_setting('p.payload64'),0,1)->>'state','queued',
  'the payload-bearing wrapper admits the signed replay and enqueues the row');
select set_config('p.operation_replay','28100000-0000-4000-8000-000000000048',true);
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,
  fence,state,expires_at,transaction_id)
values('!publication:test','$replay',current_setting('p.agent')::uuid,current_setting('p.owner')::uuid,
  current_setting('p.executor')::uuid,repeat('8',64),'OWNER','PUB-TEST',current_setting('p.operation_replay')::uuid,
  'completed',clock_timestamp()+interval '1 hour',gen_random_uuid());
select is(atum.agent_home_publication_enqueue(
  current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,
  jsonb_build_object('fence',(current_setting('p.fence')::jsonb)||jsonb_build_object(
      'operation',jsonb_build_object('kind','invocation','id',current_setting('p.operation_replay')::uuid)),
    'expectedPlacementRevision',9,'moveSerializationRevision',9,
    'outboxId','28100000-0000-4000-8000-000000000049','roomId','!publication:test',
    'transactionId','txn-replayed-frame',
    'payloadSha256',encode(extensions.digest(decode(current_setting('p.payload64'),'base64'),'sha256'),'hex'),
    'replay',jsonb_build_object('commandId','28100000-0000-4000-8000-000000000042','sequence',42,
      'issuedAt',floor(extract(epoch from clock_timestamp())*1000)::bigint,
      'expiresAt',floor(extract(epoch from clock_timestamp()+interval '5 minutes')*1000)::bigint,
      'nonce',repeat('Q',43))),
  current_setting('p.signer'),true,'m.room.message',current_setting('p.payload64'),0,1)->>'reason','replayed',
  'the payload-bearing wrapper rejects a replayed nonce/sequence');
select is((select state from atum_private.agent_home_publication_outbox
  where outbox_id='28100000-0000-4000-8000-000000000049'),'refused',
  'a replay refusal leaves no payloadless claimable row');
do $compat$
declare binding jsonb;
begin
  if to_regprocedure('atum.agent_home_checkpoint_archive_upload_begin(uuid,uuid,uuid,bigint,uuid,bigint)') is null then return; end if;
  binding:=atum.agent_home_checkpoint_archive_upload_begin(current_setting('p.owner')::uuid,
    current_setting('p.agent')::uuid,current_setting('p.device')::uuid,2,
    '28100000-0000-4000-8000-000000000041'::uuid,128);
  perform atum.agent_home_checkpoint_archive_upload_complete(current_setting('p.owner')::uuid,
    current_setting('p.agent')::uuid,current_setting('p.device')::uuid,2,
    '28100000-0000-4000-8000-000000000041'::uuid,(binding->>'uploadToken')::uuid,128,repeat('a',64));
end $compat$;
select is(atum.agent_home_checkpoint_commit(current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,
  jsonb_build_object('checkpointId','28100000-0000-4000-8000-000000000041','generation',2,'parentGeneration',1,
    'expectedHomeEpoch',4,'expectedPlacementRevision',9,'manifestSha256',repeat('d',64),'uploadVerified',true,
    'fence',current_setting('p.fence')::jsonb,
    'replay',jsonb_build_object('commandId','28100000-0000-4000-8000-000000000043','sequence',43,
      'issuedAt',floor(extract(epoch from clock_timestamp())*1000)::bigint,
      'expiresAt',floor(extract(epoch from clock_timestamp()+interval '5 minutes')*1000)::bigint,
      'nonce',repeat('R',43)),
    'signerKeyId',current_setting('p.signer'),'signatureValid',true))->>'outcome','committed',
  'a real checkpoint commit advances placement revision without changing home epoch');
select set_config('p.claim4',atum.agent_home_publication_claim('worker-a',8,45)::text,true);
select is((select home_epoch||':'||placement_revision from atum_private.agent_home_placements
  where home_id=current_setting('p.home')::uuid),'4:10','checkpoint changed revision only');
select is(atum.agent_home_publication_lease('28100000-0000-4000-8000-000000000040','worker-a',
  (current_setting('p.claim4')::jsonb#>>'{rows,0,leaseToken}')::uuid,45)->>'outcome','sending',
  'checkpoint revision changes do not invalidate a publication in the same home epoch');

select set_config('p.operation_cap','28100000-0000-4000-8000-000000000045',true);
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,
  fence,state,expires_at,transaction_id)
values('!publication:test','$queue-cap',current_setting('p.agent')::uuid,current_setting('p.owner')::uuid,
  current_setting('p.executor')::uuid,repeat('9',64),'OWNER','PUB-TEST',current_setting('p.operation_cap')::uuid,
  'completed',clock_timestamp()+interval '1 hour',gen_random_uuid());
insert into atum_private.agent_home_publication_outbox(outbox_id,home_id,owner_principal,agent_principal,
  home_epoch,executor_term,lease_id,operation_kind,operation_id,placement_revision,room_id,transaction_id,
  payload_sha256,part_index,part_count,signer_key_id)
select gen_random_uuid(),current_setting('p.home')::uuid,current_setting('p.owner')::uuid,
  current_setting('p.agent')::uuid,4,1,current_setting('p.executor_lease')::uuid,'invocation',gen_random_uuid(),10,
  '!publication:test','cap-'||g,repeat('a',64),0,1,current_setting('p.signer')
from generate_series(1,500-(select count(*)::integer from atum_private.agent_home_publication_outbox
  where agent_principal=current_setting('p.agent')::uuid and state in ('queued','admitted','sending'))) g;
create function pg_temp.enqueue_over_cap() returns void language plpgsql as $fn$
begin
  perform atum.agent_home_publication_enqueue(current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,
    jsonb_build_object('fence',(current_setting('p.fence')::jsonb)||jsonb_build_object(
        'operation',jsonb_build_object('kind','invocation','id',current_setting('p.operation_cap')::uuid)),
      'expectedPlacementRevision',10,'moveSerializationRevision',10,
      'outboxId','28100000-0000-4000-8000-000000000046','roomId','!publication:test',
      'transactionId','txn-over-cap',
      'payloadSha256',encode(extensions.digest(decode(current_setting('p.payload64'),'base64'),'sha256'),'hex'),
      'replay',jsonb_build_object('commandId','28100000-0000-4000-8000-000000000047','sequence',47,
        'issuedAt',floor(extract(epoch from clock_timestamp())*1000)::bigint,
        'expiresAt',floor(extract(epoch from clock_timestamp()+interval '5 minutes')*1000)::bigint,
        'nonce',repeat('S',43))),
    current_setting('p.signer'),true,'m.room.message',current_setting('p.payload64'),0,1);
end $fn$;
select is(pg_temp.err('select pg_temp.enqueue_over_cap()'),'PT429:agent_home_publication_queue_full',
  'an agent cannot enqueue more than five hundred nonterminal publication rows');

select ok(has_function_privilege('service_role',f,'EXECUTE')
    and not has_function_privilege('anon',f,'EXECUTE')
    and not has_function_privilege('authenticated',f,'EXECUTE')
    and not has_function_privilege('public',f,'EXECUTE'),f||' is service-role only')
from unnest(array[
  'atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text,integer,integer)',
  'atum.agent_home_publication_publisher_binding(uuid,uuid,uuid)',
  'atum.agent_home_publication_publisher_session(uuid,uuid,uuid,text)',
  'atum.agent_home_publication_publisher_session_clear(uuid,uuid,uuid,text)',
  'atum.agent_home_publication_claim(text,integer,integer)',
  'atum.agent_home_publication_lease(uuid,text,uuid,integer)',
  'atum.agent_home_publication_complete(uuid,text,uuid,text)',
  'atum.agent_home_publication_receipts_sweep(integer)',
  'atum.agent_home_publication_fail(uuid,text,uuid,text)'
]) f;
select ok(not has_function_privilege('service_role',
  'atum_private.agent_home_publication_apply_receipt(uuid,uuid,text,uuid)','EXECUTE'),
  'receipt projection helper remains private');
select ok(not has_table_privilege(r,t,'SELECT,INSERT,UPDATE,DELETE'),t||' has no direct grant for '||r)
from unnest(array['public','anon','authenticated','service_role']) r cross join unnest(array[
  'atum_private.agent_home_publication_payloads','atum_private.agent_home_publication_publishers'
]) t;

select * from finish();
rollback;
