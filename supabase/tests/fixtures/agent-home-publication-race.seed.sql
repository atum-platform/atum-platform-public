\set ON_ERROR_STOP on
select set_config('race.owner',atum.matrix_resolve_principal('https://publication-race.test/','OWNER')->>'principal',false);
select set_config('race.agent',atum.matrix_assign_agent(current_setting('race.owner')::uuid,'https://publication-race.test/',
  'agent','@agent:publication-race.test')::text,false);
select atum.matrix_human_user_record(current_setting('race.owner')::uuid,'https://publication-race.test/',
  'OWNER','@owner:publication-race.test');
select set_config('race.home','28110000-0000-4000-8000-000000000001',false);
select set_config('race.operation','28110000-0000-4000-8000-000000000002',false);
select set_config('race.move','28110000-0000-4000-8000-000000000003',false);
select set_config('race.key','28110000-0000-4000-8000-000000000004',false);
select set_config('race.executor_lease','28110000-0000-4000-8000-000000000010',false);

insert into atum.matrix_executors(id,owner,device,session_id,operation_id,state,expires_at,agent,kind)
values('28110000-0000-4000-8000-000000000005',current_setting('race.owner')::uuid,'RACE-EXECUTOR','RACESESSION',
  gen_random_uuid(),'active',clock_timestamp()+interval '1 hour',current_setting('race.agent')::uuid,'cloud');
insert into atum_private.cloud_lease_generations(agent,generation)
values(current_setting('race.agent')::uuid,1);
insert into atum_private.matrix_executor_leases(agent,owner,executor,device,acquired_at,expires_at,token)
values(current_setting('race.agent')::uuid,current_setting('race.owner')::uuid,
  '28110000-0000-4000-8000-000000000005','RACE-EXECUTOR',clock_timestamp(),
  clock_timestamp()+interval '1 hour',current_setting('race.executor_lease')::uuid);
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,
  fence,state,expires_at,transaction_id)
values('!race:publication.test','$source',current_setting('race.agent')::uuid,current_setting('race.owner')::uuid,
  '28110000-0000-4000-8000-000000000005',repeat('a',64),'OWNER','RACE-EXECUTOR',
  current_setting('race.operation')::uuid,'completed',clock_timestamp()+interval '1 hour',gen_random_uuid());

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select '28110000-0000-4000-8000-000000000006',current_setting('race.owner')::uuid,'Race target','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:publication-race.test','RACE-TARGET','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,
  array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('31',91),'hex'),decode(repeat('32',91),'hex'))) keys(identity_key,approval_key);

insert into atum_private.agent_home_policies(agent_principal,owner_principal)
values(current_setting('race.agent')::uuid,current_setting('race.owner')::uuid);
insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,
  home_epoch,placement_revision,selected_generation,rollback_floor_generation)
values(current_setting('race.home')::uuid,current_setting('race.owner')::uuid,current_setting('race.agent')::uuid,
  'cloud',4,9,2,1);
insert into atum_private.agent_home_moves(move_id,home_id,owner_principal,agent_principal,idempotency_key,intent,status,
  source_kind,target_kind,target_device_service_id,expected_home_epoch,expected_placement_revision,drain_result,
  drain_acked_at,checkpoint_generation)
values(current_setting('race.move')::uuid,current_setting('race.home')::uuid,current_setting('race.owner')::uuid,
  current_setting('race.agent')::uuid,current_setting('race.key')::uuid,'manual','ready_to_commit','cloud','mac',
  '28110000-0000-4000-8000-000000000006',4,9,'quiesced',clock_timestamp(),2);
insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,generation,
  parent_generation,producing_home_epoch,expected_placement_revision,move_id,manifest_sha256,upload_verified,state,committed_at)
values
  ('28110000-0000-4000-8000-000000000007',current_setting('race.home')::uuid,current_setting('race.owner')::uuid,
    current_setting('race.agent')::uuid,1,null,4,8,null,repeat('0',64),true,'genesis',clock_timestamp()),
  ('28110000-0000-4000-8000-000000000008',current_setting('race.home')::uuid,current_setting('race.owner')::uuid,
    current_setting('race.agent')::uuid,2,1,4,9,current_setting('race.move')::uuid,repeat('1',64),true,'committed',clock_timestamp());
update atum_private.agent_home_placements set active_move_id=current_setting('race.move')::uuid
  where home_id=current_setting('race.home')::uuid;

insert into atum_private.agent_home_publication_outbox(outbox_id,home_id,owner_principal,agent_principal,
  home_epoch,executor_term,lease_id,operation_kind,operation_id,placement_revision,room_id,transaction_id,payload_sha256)
select '28110000-0000-4000-8000-000000000009',current_setting('race.home')::uuid,current_setting('race.owner')::uuid,
  current_setting('race.agent')::uuid,4,1,current_setting('race.executor_lease')::uuid,
  'invocation',current_setting('race.operation')::uuid,9,
  '!race:publication.test','txn-move-wins',encode(extensions.digest(convert_to('{"msgtype":"m.text","body":"race"}','UTF8'),'sha256'),'hex');
insert into atum_private.agent_home_publication_payloads(outbox_id,event_type,payload_bytes,payload_sha256)
select '28110000-0000-4000-8000-000000000009','m.room.message',convert_to('{"msgtype":"m.text","body":"race"}','UTF8'),payload_sha256
from atum_private.agent_home_publication_outbox where outbox_id='28110000-0000-4000-8000-000000000009';
update atum_private.agent_home_publication_outbox set created_at=(select drain_acked_at-interval '1 second'
  from atum_private.agent_home_moves where move_id=current_setting('race.move')::uuid)
  where outbox_id='28110000-0000-4000-8000-000000000009';

-- Seed an admitted lease while no active move is visible. The race script crosses it to sending,
-- restores the ready move, and proves commit waits for that live PUT lease to expire.
update atum_private.agent_home_placements set active_move_id=null where home_id=current_setting('race.home')::uuid;
select atum.agent_home_publication_claim('race-worker',1,45);
