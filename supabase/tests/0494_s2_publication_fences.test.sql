\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/agent-home-publication-race.seed.sql
-- Reset only the existing fixture's publication lease, keeping its native home,
-- payload, executor and identity records. Every probe rolls back its writes.
update atum_private.agent_home_publication_outbox set lease_token=null,lease_owner=null,lease_expires_at=null,
 state='queued',next_attempt_at=clock_timestamp()-interval '1 second'
 where outbox_id='28110000-0000-4000-8000-000000000009';
create function pg_temp.probe(command text) returns jsonb language plpgsql as $$
declare result jsonb;
begin
 begin
   execute command into result;
   raise exception using errcode='Z0494',message=coalesce(result::text,'null');
 exception when sqlstate 'Z0494' then return sqlerrm::jsonb;
 end;
end $$;
create temp table publication_calls(name text,command text);
insert into publication_calls values
 ('bulk',$q$select atum.agent_home_publication_claim('round2',8,45)$q$),
 ('one',$q$select atum.agent_home_publication_claim_one('28110000-0000-4000-8000-000000000009','round2',45)$q$);
select is(jsonb_typeof(pg_temp.probe(command)->'rows'),'array','legacy publication normal rows: '||name) from publication_calls;
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer)
 values(current_setting('race.agent')::uuid,current_setting('race.owner')::uuid,'hermes',1,gen_random_uuid());
select is(pg_temp.probe(command),'{"rows":[]}'::jsonb,
 'Hermes publication fenced: '||name) from publication_calls;
select atum.agent_home_publication_claim_one('28110000-0000-4000-8000-000000000009','round3',45);
select is((select state from atum_private.agent_home_publication_outbox
 where outbox_id='28110000-0000-4000-8000-000000000009'),'refused','Hermes work reaches terminal state');
select is((select count(*) from atum_private.agent_home_publication_payloads
 where outbox_id='28110000-0000-4000-8000-000000000009'),0::bigint,'retired payload erased');
update atum_private.agent_home_publication_outbox set state='sending'
 where outbox_id='28110000-0000-4000-8000-000000000009';
select atum.agent_home_publication_claim_one('28110000-0000-4000-8000-000000000009','round3',45);
select is((select state||'/'||refusal_reason from atum_private.agent_home_publication_outbox
 where outbox_id='28110000-0000-4000-8000-000000000009'),'uncertain/effect_unknown','in-flight publication retains uncertain outcome');
-- Restore queue shape only for the independent pending-sweep projection probes.
update atum_private.agent_home_publication_outbox set state='queued'
 where outbox_id='28110000-0000-4000-8000-000000000009';
-- For pending-sweep discovery use the same native occurrence/finding stores as 0316.
-- The completed occurrence is synthetic and performs no execution.
update atum_private.agent_runtime set runtime='controller' where agent=current_setting('race.agent')::uuid;
insert into atum_private.cloud_occurrences(id,owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,
 catchup_window_ms,room,state,outcome,transaction_id,expires_at,kind,execution_home,sweep_terminal_disposition,
 sweep_settings_revision,sweep_policy_version,sweep_claim_request,sweep_claim_fingerprint,
 sweep_result_fingerprint,sweep_settlement_request_hash,sweep_receipt_id,sweep_settlement_result)
 values('49400000-0000-4000-8000-000000000020',current_setting('race.owner')::uuid,current_setting('race.agent')::uuid,
 '28110000-0000-4000-8000-000000000005','sys_followup_sweep_v1',1,repeat('a',64),1800000,'!race:publication.test',
 'completed','answered',gen_random_uuid(),clock_timestamp()+interval '1 hour','followup_sweep','mac','offer',1,2,gen_random_uuid(),repeat('b',64),repeat('c',64),repeat('d',64),gen_random_uuid(),'{}');
insert into atum_private.agent_sweep_findings(owner,agent,occurrence,finding_hash,state,expires_at)
 values(current_setting('race.owner')::uuid,current_setting('race.agent')::uuid,'49400000-0000-4000-8000-000000000020',
 repeat('a',64),'pending',clock_timestamp()+interval '1 hour');
update atum_private.agent_home_publication_outbox set operation_kind='job',operation_id='49400000-0000-4000-8000-000000000020'
 where outbox_id='28110000-0000-4000-8000-000000000009';
select is(atum.agent_sweep_pending_publications(8),'["28110000-0000-4000-8000-000000000009"]'::jsonb,'controller pending sweep discoverable');
update atum_private.agent_runtime set runtime='hermes',desired='stopped' where agent=current_setting('race.agent')::uuid;
select is(atum.agent_sweep_pending_publications(8),'[]'::jsonb,'stopped Hermes pending sweep excluded');
update atum_private.agent_runtime set runtime='controller',desired='running' where agent=current_setting('race.agent')::uuid;
-- The cutover terminalized this row and other cutover paths may age the sweep inputs. Restore every
-- input the 0328 projection reads, so this proves only that 0494's filter admits controller authority again.
update atum_private.agent_home_publication_outbox set state='queued',refusal_reason=null,
 lease_token=null,lease_owner=null,lease_expires_at=null,attempt_count=0,next_attempt_at=clock_timestamp()
 where outbox_id='28110000-0000-4000-8000-000000000009';
update atum_private.cloud_occurrences set state='completed',sweep_terminal_disposition='offer',published_event=null,
 execution_home='mac' where id='49400000-0000-4000-8000-000000000020';
insert into atum_private.agent_sweep_findings(owner,agent,occurrence,finding_hash,state,expires_at)
 values(current_setting('race.owner')::uuid,current_setting('race.agent')::uuid,'49400000-0000-4000-8000-000000000020',
 repeat('e',64),'pending',clock_timestamp()+interval '1 hour');
select is(atum.agent_sweep_pending_publications(8),'["28110000-0000-4000-8000-000000000009"]'::jsonb,'controller authority restores pending sweep');
select is(jsonb_typeof(pg_temp.probe(command)->'rows'),'array','controller authority restores publication shape: '||name) from publication_calls;

-- Another owner's controller home remains claimable beside a frozen Hermes sweep.
select set_config('other.owner',atum.matrix_resolve_principal('https://publication-other.test/','OWNER')->>'principal',false);
select set_config('other.agent',atum.matrix_assign_agent(current_setting('other.owner')::uuid,'https://publication-other.test/',
  'agent','@agent:publication-other.test')::text,false);
select atum.matrix_human_user_record(current_setting('other.owner')::uuid,'https://publication-other.test/',
  'OWNER','@owner:publication-other.test');
select set_config('other.home','28120000-0000-4000-8000-000000000001',false);
select set_config('other.operation','28120000-0000-4000-8000-000000000002',false);
select set_config('other.move','28120000-0000-4000-8000-000000000003',false);
select set_config('other.key','28120000-0000-4000-8000-000000000004',false);
select set_config('other.executor_lease','28120000-0000-4000-8000-000000000010',false);

insert into atum.matrix_executors(id,owner,device,session_id,operation_id,state,expires_at,agent,kind)
values('28120000-0000-4000-8000-000000000005',current_setting('other.owner')::uuid,'RACE-EXECUTOR-OTHER','RACESESSION',
  gen_random_uuid(),'active',clock_timestamp()+interval '1 hour',current_setting('other.agent')::uuid,'cloud');
insert into atum_private.cloud_lease_generations(agent,generation)
values(current_setting('other.agent')::uuid,1);
insert into atum_private.matrix_executor_leases(agent,owner,executor,device,acquired_at,expires_at,token)
values(current_setting('other.agent')::uuid,current_setting('other.owner')::uuid,
  '28120000-0000-4000-8000-000000000005','RACE-EXECUTOR-OTHER',clock_timestamp(),
  clock_timestamp()+interval '1 hour',current_setting('other.executor_lease')::uuid);
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,
  fence,state,expires_at,transaction_id)
values('!other:publication.test','$source',current_setting('other.agent')::uuid,current_setting('other.owner')::uuid,
  '28120000-0000-4000-8000-000000000005',repeat('a',64),'OWNER','RACE-EXECUTOR-OTHER',
  current_setting('other.operation')::uuid,'completed',clock_timestamp()+interval '1 hour',gen_random_uuid());

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
-- Distinct device identity: device_services identity/approval keys, device id and fingerprint are unique.
select '28120000-0000-4000-8000-000000000006',current_setting('other.owner')::uuid,'Other target','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:publication-other.test','RACE-TARGET-OTHER','bI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,
  array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('41',91),'hex'),decode(repeat('42',91),'hex'))) keys(identity_key,approval_key);

insert into atum_private.agent_home_policies(agent_principal,owner_principal)
values(current_setting('other.agent')::uuid,current_setting('other.owner')::uuid);
insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,
  home_epoch,placement_revision,selected_generation,rollback_floor_generation)
values(current_setting('other.home')::uuid,current_setting('other.owner')::uuid,current_setting('other.agent')::uuid,
  'cloud',4,9,2,1);
insert into atum_private.agent_home_moves(move_id,home_id,owner_principal,agent_principal,idempotency_key,intent,status,
  source_kind,target_kind,target_device_service_id,expected_home_epoch,expected_placement_revision,drain_result,
  drain_acked_at,checkpoint_generation)
values(current_setting('other.move')::uuid,current_setting('other.home')::uuid,current_setting('other.owner')::uuid,
  current_setting('other.agent')::uuid,current_setting('other.key')::uuid,'manual','ready_to_commit','cloud','mac',
  '28120000-0000-4000-8000-000000000006',4,9,'quiesced',clock_timestamp(),2);
insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,generation,
  parent_generation,producing_home_epoch,expected_placement_revision,move_id,manifest_sha256,upload_verified,state,committed_at)
values
  ('28120000-0000-4000-8000-000000000007',current_setting('other.home')::uuid,current_setting('other.owner')::uuid,
    current_setting('other.agent')::uuid,1,null,4,8,null,repeat('0',64),true,'genesis',clock_timestamp()),
  ('28120000-0000-4000-8000-000000000008',current_setting('other.home')::uuid,current_setting('other.owner')::uuid,
    current_setting('other.agent')::uuid,2,1,4,9,current_setting('other.move')::uuid,repeat('1',64),true,'committed',clock_timestamp());
update atum_private.agent_home_placements set active_move_id=current_setting('other.move')::uuid
  where home_id=current_setting('other.home')::uuid;

insert into atum_private.agent_home_publication_outbox(outbox_id,home_id,owner_principal,agent_principal,
  home_epoch,executor_term,lease_id,operation_kind,operation_id,placement_revision,room_id,transaction_id,payload_sha256)
select '28120000-0000-4000-8000-000000000009',current_setting('other.home')::uuid,current_setting('other.owner')::uuid,
  current_setting('other.agent')::uuid,4,1,current_setting('other.executor_lease')::uuid,
  'invocation',current_setting('other.operation')::uuid,9,
  '!other:publication.test','txn-move-wins',encode(extensions.digest(convert_to('{"msgtype":"m.text","body":"other"}','UTF8'),'sha256'),'hex');
insert into atum_private.agent_home_publication_payloads(outbox_id,event_type,payload_bytes,payload_sha256)
select '28120000-0000-4000-8000-000000000009','m.room.message',convert_to('{"msgtype":"m.text","body":"other"}','UTF8'),payload_sha256
from atum_private.agent_home_publication_outbox where outbox_id='28120000-0000-4000-8000-000000000009';
update atum_private.agent_home_publication_outbox set created_at=(select drain_acked_at-interval '1 second'
  from atum_private.agent_home_moves where move_id=current_setting('other.move')::uuid)
  where outbox_id='28120000-0000-4000-8000-000000000009';

-- Seed an admitted lease while no active move is visible. The other script crosses it to sending,
-- restores the ready move, and proves commit waits for that live PUT lease to expire.
update atum_private.agent_home_placements set active_move_id=null where home_id=current_setting('other.home')::uuid;
select atum.agent_home_publication_claim('other-worker',1,45);

update atum_private.agent_home_publication_outbox set state='queued',lease_token=null,
 lease_owner=null,lease_expires_at=null,next_attempt_at=clock_timestamp()-interval '1 second'
 where outbox_id='28120000-0000-4000-8000-000000000009';
-- An invocation on the first agent remains mutable even after its job export.
insert into atum_private.agent_home_publication_outbox(outbox_id,home_id,owner_principal,agent_principal,
 home_epoch,executor_term,lease_id,operation_kind,operation_id,placement_revision,room_id,transaction_id,payload_sha256)
select '49400000-0000-4000-8000-000000000030',home_id,owner_principal,agent_principal,
 home_epoch,executor_term,lease_id,'invocation',current_setting('race.operation')::uuid,
 placement_revision,room_id,'round4-mutable',payload_sha256
 from atum_private.agent_home_publication_outbox where outbox_id='28110000-0000-4000-8000-000000000009';
insert into atum_private.agent_home_publication_payloads(outbox_id,event_type,payload_bytes,payload_sha256)
select outbox_id,'m.room.message',convert_to('{"msgtype":"m.text","body":"race"}','UTF8'),payload_sha256
 from atum_private.agent_home_publication_outbox where outbox_id='28110000-0000-4000-8000-000000000009';
update atum_private.agent_runtime set mac_jobs_export='{}' where agent=current_setting('race.agent')::uuid;
select throws_ok($$update atum_private.agent_home_publication_outbox set state='queued'
 where outbox_id='28110000-0000-4000-8000-000000000009'$$,
 '55000','mac_jobs_export_frozen','fixture sweep is protected by the real export guard');
select lives_ok($$update atum_private.agent_runtime set runtime='hermes',desired='stopped'
 where agent=current_setting('race.agent')::uuid$$,'cutover isolates frozen sweep from mutable publication');
select is((select state from atum_private.agent_home_publication_outbox
 where outbox_id='49400000-0000-4000-8000-000000000030'),'refused','cutover terminalizes mutable row');
select is((select state from atum_private.agent_home_publication_outbox
 where outbox_id='28110000-0000-4000-8000-000000000009'),'queued','cutover leaves frozen sweep untouched');
select is(atum.agent_home_publication_claim_one('28110000-0000-4000-8000-000000000009','round4',45),
 '{"rows":[]}'::jsonb,'frozen Hermes targeted claim is empty');
-- Force the expiry preflight too, which runs before bulk discovery.
update atum_private.agent_sweep_findings set expires_at=clock_timestamp()-interval '1 second'
 where occurrence='49400000-0000-4000-8000-000000000020';
create temp table round4_bulk as select atum.agent_home_publication_claim('round4',8,45) result;
select is(jsonb_array_length((select result->'rows' from round4_bulk)),1,'bulk claims another home without touching frozen Hermes');
select is((select state from atum_private.agent_home_publication_outbox
 where outbox_id='28120000-0000-4000-8000-000000000009'),'admitted','other controller home admitted');
select is((select state from atum_private.agent_home_publication_outbox
 where outbox_id='28110000-0000-4000-8000-000000000009'),'queued','bulk and expiry leave frozen Hermes untouched');
select is((select count(*) from atum_private.agent_home_publication_payloads
 where outbox_id='28110000-0000-4000-8000-000000000009'),1::bigint,'frozen payload remains intact');
select * from finish();
rollback;
