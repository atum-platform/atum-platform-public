begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select set_config('p.owner',atum.matrix_resolve_principal('https://cloud-only.test/','OWNER')->>'principal',true);
-- These reviewed production hashes are part of the behavior contract. Generic CI
-- runs this file after migrations, without the dedicated upgrade harness's tables.
select is((select bool_and(coalesce(md5(p.prosrc)=e.body_md5,false))
  from (values
    ('atum_private.matrix_execution_policy_snapshot(uuid,uuid)','614b6b16136c591fee70c1d5f74e4f63'),
    -- 0497 inserts the Hermes 409 inventory_changed refusal after the authorization marker;
    -- these are the 0238 production bodies with exactly that insertion (pre-0497: 566b441c…/bcd85f80…).
    ('atum.matrix_execution_policy_write(uuid,uuid,jsonb)','bd3e5e57a7e3c9d77ed17696bee93cd4'),
    ('atum.matrix_execution_policy_off(uuid,uuid,jsonb)','92f7e7ce931abbcdf71702195168eea1')
  ) e(signature,body_md5)
  left join pg_proc p on p.oid=to_regprocedure(e.signature)),true,
  'flag-off policy bodies are exactly production');

-- Own the second agent/policy used by the independent-revision and intent
-- assertions, whether this suite runs standalone or after populated-upgrade replay.
select set_config('p.upgradeOwner',atum.matrix_resolve_principal(
  'https://cloud-only-upgrade.test/','OWNER')->>'principal',true);
select set_config('p.upgradeAgent',atum.matrix_assign_agent(current_setting('p.upgradeOwner')::uuid,
  'https://cloud-only-upgrade.test/','agent','@agent:cloud-only-upgrade.test')::text,true);
insert into atum_private.matrix_execution_policies(agent,owner,revision,destination_order,disabled,legacy_answering_mode,updated_at)
values(current_setting('p.upgradeAgent')::uuid,current_setting('p.upgradeOwner')::uuid,99,
  array['cloud','mac:22222222-2222-4222-8222-222222222222'],
  array['mac:22222222-2222-4222-8222-222222222222'],'local',clock_timestamp())
on conflict(agent) do nothing;
update atum.matrix_agents set answering_mode='cloud' where principal=current_setting('p.upgradeAgent')::uuid;

select set_config('p.agent',atum.matrix_assign_agent(current_setting('p.owner')::uuid,'https://cloud-only.test/','agent','@agent:cloud-only.test')::text,true);
create function pg_temp.policy() returns jsonb language sql as $$ select atum.matrix_execution_policy_read(current_setting('p.owner')::uuid,current_setting('p.agent')::uuid) $$;
create function pg_temp.save(p_order jsonb,p_disabled jsonb default '[]') returns jsonb language sql as $$
select atum.matrix_execution_policy_write(current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,
jsonb_build_object('requestId',gen_random_uuid(),'expectedRevision',pg_temp.policy()->'revision','order',p_order,'disabled',p_disabled)) $$;
select 'CLOUD_POLICY_FIXTURE '||jsonb_build_object('case','default','value',pg_temp.policy())::text;
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at)
select id,current_setting('p.owner')::uuid,label,'26.6.2',identity_key,atum_private.key_id(identity_key),
  approval_key,atum_private.key_id(approval_key),'@owner:authority.test',matrix_device,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active',created_at
from (values
  ('22222222-2222-4222-8222-222222222222'::uuid,'Mac A','MAC-A',decode(repeat('11',91),'hex'),decode(repeat('12',91),'hex'),'2026-10-13T00:00:00Z'::timestamptz),
  ('33333333-3333-4333-8333-333333333333'::uuid,'Mac B','MAC-B',decode(repeat('21',91),'hex'),decode(repeat('22',91),'hex'),'2026-10-13T00:01:00Z'::timestamptz)
) d(id,label,matrix_device,identity_key,approval_key,created_at);
set local role service_role;
select is(atum.agent_home_cloud_only_status()->>'enabled','false','installed off');
reset role;
select set_config('p.saveRequest',gen_random_uuid()::text,true);
select set_config('p.offInput',jsonb_build_object('requestId',current_setting('p.saveRequest'),'expectedRevision',pg_temp.policy()->'revision','order',pg_temp.policy()->'order','disabled','[]'::jsonb)::text,true);
select atum.matrix_execution_policy_write(current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,current_setting('p.offInput')::jsonb);
select set_config('p.before',pg_temp.policy()::text,true);
select 'CLOUD_POLICY_FIXTURE '||jsonb_build_object('case','off','value',pg_temp.policy())::text;
select is((select revision::integer from atum_private.matrix_execution_policies p join atum.principal_identities i on i.principal=p.owner where i.issuer='https://cloud-only-upgrade.test/'),99,'other agent revision stays 99 after this save');
select atum_private.agent_home_cloud_only_set(true,'native test');
select ok((pg_temp.policy()->>'revision')::bigint>(current_setting('p.before')::jsonb->>'revision')::bigint,'activation advances effective revision');
select 'CLOUD_POLICY_FIXTURE '||jsonb_build_object('case','activated','value',pg_temp.policy())::text;
select 'CLOUD_POLICY_FIXTURE '||jsonb_build_object('case','off-input','value',current_setting('p.offInput')::jsonb)::text;
select 'CLOUD_POLICY_FIXTURE '||jsonb_build_object('case','replay-activated','value',atum.matrix_execution_policy_write(current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,current_setting('p.offInput')::jsonb))::text;
select is(atum.matrix_execution_policy_write(current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,current_setting('p.offInput')::jsonb)->'_executionPolicyError'->>'reason','revision_conflict','old successful request is refused across activation');
select is(pg_temp.policy()->'order','["cloud"]'::jsonb,'cloud-only projection');
select 'CLOUD_POLICY_FIXTURE '||jsonb_build_object('case','legacy-refusal','value',pg_temp.save('["cloud","mac:22222222-2222-4222-8222-222222222222","mac:33333333-3333-4333-8333-333333333333"]'))::text;
select is(pg_temp.save('["cloud","mac:11111111-1111-4111-8111-111111111111"]')->'_executionPolicyError'->>'reason','inventory_changed','legacy Macs explicitly refused');
select is(pg_temp.save('["cloud"]','["cloud"]')->'_executionPolicyError'->>'reason','inventory_changed','sole cloud disable refused');
select set_config('p.revision',pg_temp.policy()->>'revision',true);
select 'CLOUD_POLICY_FIXTURE '||jsonb_build_object('case','noop','value',pg_temp.save('["cloud"]'))::text;
select ok((pg_temp.save('["cloud"]')->>'revision')::bigint>current_setting('p.revision')::bigint,'no-op save advances revision');
select throws_ok(format('update atum.matrix_agents set answering_mode=''local'' where principal=%L::uuid',current_setting('p.agent')),'PT409','matrix_conflict','all internal local answering updates refused');
select is(atum.matrix_execution_policy_off(current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,
jsonb_build_object('requestId',gen_random_uuid(),'expectedRevision',pg_temp.policy()->'revision'))->'_executionPolicyError'->>'reason','inventory_changed','legacy off refused');
select lives_ok(format('select atum.agent_home_owner_snapshot(%L::uuid,%L::uuid)',current_setting('p.owner'),current_setting('p.agent')),'unplaced agent gets a cloud home without executor');
select is((select location_kind from atum_private.agent_home_placements where agent_principal=current_setting('p.agent')::uuid),'cloud','new home is cloud');
select throws_ok(format('update atum_private.agent_home_placements set location_kind=''mac'',location_device_service_id=gen_random_uuid() where agent_principal=%L::uuid',current_setting('p.agent')),'PT409','agent_home_unavailable','placement guard precedes FK validation');
insert into atum_private.cloud_disclosures(kind,version) values('cloud',1);
insert into atum_private.cloud_controllers(id,capacity) values('42500000-0000-4000-8000-000000000001',1);
select ok((atum.mobile_agent_lifecycle_capability(current_setting('p.owner')::uuid)->>'available')::boolean,'unfunded lifecycle available');
select set_config('p.enroll',atum.cloud_enrollment_create(current_setting('p.owner')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'kind','cloud','agentPrincipal',current_setting('p.agent'),'ownerDevice','NATIVE','disclosureVersion',1,'disclosureBasis','service_policy'))::text,true);
select is(atum.cloud_admission_reserve(current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,'{}'::jsonb,'cloud-only-unfunded',100,60)->>'state','denied','unfunded admission refuses before model execution');
select is((select count(*)::integer from atum.cloud_admission_reservations where owner=current_setting('p.owner')::uuid),0,'unfunded enrollment creates zero model funding reservations');
select is(current_setting('p.enroll')::jsonb->'enrollment'->>'disclosureBasis','service_policy','basis projected');
select ok((select accepted_at is null from atum_private.cloud_consent_epochs where owner=current_setting('p.owner')::uuid),'service policy never fabricates acceptance');
update atum_private.cloud_consent_epochs set disclosure_basis='presented',accepted_at='2026-11-01T00:00:00Z' where owner=current_setting('p.owner')::uuid;
select set_config('p.createRequest',gen_random_uuid()::text,true);
select set_config('p.create',atum.matrix_agent_create_begin(current_setting('p.owner')::uuid,current_setting('p.createRequest')::uuid,'Second')::text,true);
select set_config('p.second',(atum.matrix_agent_create_finish(current_setting('p.owner')::uuid,current_setting('p.createRequest')::uuid,'https://cloud-only.test/','SECOND','@'||(current_setting('p.create')::jsonb->>'username')||':cloud-only.test')->'agent'->>'principal'),true);
select lives_ok(format('select atum.cloud_enrollment_create(%L::uuid,jsonb_build_object(''requestId'',gen_random_uuid(),''kind'',''cloud'',''agentPrincipal'',%L,''ownerDevice'',''NATIVE'',''disclosureVersion'',1,''disclosureBasis'',''service_policy''))',current_setting('p.owner'),current_setting('p.second')),'enrollment count at capacity is not admission');
select ok(atum_private.cloud_consent_current(current_setting('p.owner')::uuid,'cloud',1),'service-policy enrollment is valid execution authority');
select is((select accepted_at::text from atum_private.cloud_consent_epochs where owner=current_setting('p.owner')::uuid),'2026-11-01 00:00:00+00','service-policy enrollment preserves genuine acceptance');
select is((select count(*)::integer from atum_private.cloud_enrollments where controller='42500000-0000-4000-8000-000000000001'),2,'over-capacity enrollment persisted');
update atum_private.cloud_controllers set active=false;
select is(atum.mobile_agent_lifecycle_capability(current_setting('p.owner')::uuid)->>'reason','capacity_unavailable','only no controller is capacity unavailable');
select lives_ok(format('select atum.agent_home_owner_snapshot(%L::uuid,%L::uuid)',current_setting('p.owner'),current_setting('p.second')),'no controller still has cloud placement');
update atum_private.cloud_controllers set active=true;
select set_config('p.request',gen_random_uuid()::text,true);
select set_config('p.begin',atum.mobile_agent_lifecycle_begin(current_setting('p.owner')::uuid,jsonb_build_object('requestId',current_setting('p.request'),'displayName','New','ownerDevice','NATIVE','disclosureVersion',1,'disclosureBasis','service_policy'))::text,true);
select is(atum.mobile_agent_lifecycle_resume(current_setting('p.owner')::uuid,current_setting('p.request')::uuid)->>'disclosureBasis','service_policy','resume persists basis');
select throws_ok($q$insert into atum_private.agent_home_moves(target_kind) values('mac')$q$,'PT409','agent_home_unavailable','Mac-bound move cannot begin after activation');
select set_config('p.revision',pg_temp.policy()->>'revision',true);
select atum_private.agent_home_cloud_only_set(false,'rollback test');
select ok((pg_temp.policy()->>'revision')::bigint>current_setting('p.revision')::bigint,'deactivation advances effective revision');
select is(atum.mobile_agent_lifecycle_resume(current_setting('p.owner')::uuid,current_setting('p.request')::uuid)->>'disclosureBasis','service_policy','flag transition preserves evidence');
select 'CLOUD_POLICY_FIXTURE '||jsonb_build_object('case','replay-deactivated','value',atum.matrix_execution_policy_write(current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,current_setting('p.offInput')::jsonb))::text;
select 'CLOUD_POLICY_FIXTURE '||jsonb_build_object('case','deactivated','value',pg_temp.policy())::text;
select is(atum.mobile_agent_lifecycle_begin(current_setting('p.owner')::uuid,jsonb_build_object('requestId',current_setting('p.request'),'displayName','New','ownerDevice','NATIVE','disclosureVersion',1,'disclosureBasis','service_policy')),current_setting('p.begin')::jsonb,'retry survives interruption and deactivation without changing evidence');
select throws_ok(format('select atum.mobile_agent_lifecycle_begin(%L::uuid,jsonb_build_object(''requestId'',%L,''displayName'',''New'',''ownerDevice'',''NATIVE'',''disclosureVersion'',1))',current_setting('p.owner'),current_setting('p.request')),'PT409','matrix_conflict','basis is bound into idempotency fingerprint');
select is((select destination_order from atum_private.matrix_execution_policies p join atum.principal_identities i on i.principal=p.owner where i.issuer='https://cloud-only-upgrade.test/' limit 1),array['cloud','mac:22222222-2222-4222-8222-222222222222'],'seeded intent is not rewritten');
-- B1: 0361 inventory update and flag-off request replay. HTTP policy-off is not offered.
select pg_temp.save(pg_temp.policy()->'order');
select 'CLOUD_POLICY_FIXTURE '||jsonb_build_object('case','mac-before','value',pg_temp.policy())::text;
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
values('44444444-4444-4444-8444-444444444444',current_setting('p.owner')::uuid,'Mac C','26',decode(repeat('31',91),'hex'),atum_private.key_id(decode(repeat('31',91),'hex')),decode(repeat('32',91),'hex'),atum_private.key_id(decode(repeat('32',91),'hex')),'@owner:authority.test','MAC-C','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active');
select 'CLOUD_POLICY_FIXTURE '||jsonb_build_object('case','mac-after','value',pg_temp.policy())::text;
select set_config('p.replayOff',jsonb_build_object('requestId',gen_random_uuid(),'expectedRevision',pg_temp.policy()->'revision','order',pg_temp.policy()->'order','disabled','[]'::jsonb)::text,true);
select set_config('p.replayResult',atum.matrix_execution_policy_write(current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,current_setting('p.replayOff')::jsonb)::text,true);
select is(atum.matrix_execution_policy_write(current_setting('p.owner')::uuid,current_setting('p.agent')::uuid,current_setting('p.replayOff')::jsonb),current_setting('p.replayResult')::jsonb,'flag-off idempotent replay is exact production behavior');
select set_config('p.pending',gen_random_uuid()::text,true);
insert into atum_private.mobile_agent_lifecycle_requests(owner,request,input_hash,display_name,owner_device,disclosure_version,agent,assistant,enrollment)
select e.owner,current_setting('p.pending')::uuid,repeat('a',64),'Pending','atum-agent-create',e.disclosure_version,e.agent,a.id,e.id
from atum_private.cloud_enrollments e join atum.assistants a on a.principal=e.agent and a.owner_principal=e.owner where e.agent=current_setting('p.second')::uuid;
select ok(atum.agent_home_cloud_only_pending(current_setting('p.owner')::uuid) @> jsonb_build_array(jsonb_build_object('requestId',current_setting('p.pending'))),'pending provisioning remains resumable');
update atum_private.cloud_enrollments set state='revoking' where agent=current_setting('p.second')::uuid;
select is(atum.agent_home_cloud_only_pending(current_setting('p.owner')::uuid),'[]'::jsonb,'revoking enrollment is not a pending retry');
update atum_private.cloud_enrollments set state='revoked' where agent=current_setting('p.second')::uuid;
select is(atum.agent_home_cloud_only_pending(current_setting('p.owner')::uuid),'[]'::jsonb,'revoked enrollment is not a pending retry');
update atum_private.cloud_enrollments set state='provisioning' where agent=current_setting('p.second')::uuid;
select 'CLOUD_POLICY_FIXTURE '||jsonb_build_object('case','off-replay-input','value',current_setting('p.replayOff')::jsonb)::text;
select 'CLOUD_POLICY_FIXTURE '||jsonb_build_object('case','off-replay','value',current_setting('p.replayResult')::jsonb)::text;
update atum.matrix_agents set answering_mode='local' where principal=current_setting('p.agent')::uuid;
select throws_like($q$select atum_private.agent_home_cloud_only_set(true,'must refuse local mode')$q$,'%local_agents 1%','local answering mode blocks activation');
update atum.matrix_agents set answering_mode='cloud' where principal=current_setting('p.agent')::uuid;
update atum_private.matrix_execution_policies set disabled=array['cloud'] where agent=current_setting('p.agent')::uuid;
select throws_like($q$select atum_private.agent_home_cloud_only_set(true,'must refuse disabled cloud')$q$,'%disabled_cloud 1%','disabled cloud policy blocks activation');
update atum_private.matrix_execution_policies set disabled=array[]::text[] where agent=current_setting('p.agent')::uuid;
delete from atum_private.matrix_execution_policies where agent=current_setting('p.agent')::uuid;
select atum_private.agent_home_cloud_only_set(true,'backfill missing policy');
select ok(exists(select 1 from atum_private.matrix_execution_policies where agent=current_setting('p.agent')::uuid),'activation repairs a missing eligible policy before bumping');
select atum_private.agent_home_cloud_only_set(false,'backfill proof done');
-- A local agent without a representable destination cannot be repaired by 0361: refuse activation.
select set_config('p.deferredOwner',atum.matrix_resolve_principal('https://cloud-only-deferred.test/','OWNER')->>'principal',true);
select set_config('p.deferredAgent',atum.matrix_assign_agent(current_setting('p.deferredOwner')::uuid,'https://cloud-only-deferred.test/','agent','@agent:cloud-only-deferred.test')::text,true);
select throws_like($q$select atum_private.agent_home_cloud_only_set(true,'must refuse unrepresentable agent')$q$,'%missing_policies 1%','unrepairable missing policy blocks activation');
update atum.matrix_agents set answering_mode='cloud' where principal=current_setting('p.deferredAgent')::uuid;
-- Refusal checks with existing data, under the deactivated rollback path.
update atum_private.agent_home_placements set location_kind='mac',location_device_service_id='22222222-2222-4222-8222-222222222222' where agent_principal=current_setting('p.agent')::uuid;
select throws_like($q$select atum_private.agent_home_cloud_only_set(true,'must refuse')$q$,'%homes 1, moves 0, leases 0%','activation refuses an existing Mac home');
update atum_private.agent_home_placements set location_kind='cloud',location_device_service_id=null where agent_principal=current_setting('p.agent')::uuid;
insert into atum_private.agent_home_moves(move_id,home_id,owner_principal,agent_principal,idempotency_key,intent,status,source_kind,target_kind,target_device_service_id,expected_home_epoch,expected_placement_revision)
 select gen_random_uuid(),home_id,owner_principal,agent_principal,gen_random_uuid(),'manual','draining','cloud','mac','22222222-2222-4222-8222-222222222222',home_epoch,placement_revision from atum_private.agent_home_placements where agent_principal=current_setting('p.agent')::uuid;
select throws_like($q$select atum_private.agent_home_cloud_only_set(true,'must refuse')$q$,'%homes 0, moves 1, leases 0%','activation refuses a draining Mac-bound move');
update atum_private.agent_home_moves set status='aborted',abort_reason='owner_cancelled',terminal_at=clock_timestamp() where agent_principal=current_setting('p.agent')::uuid;
select set_config('p.local',gen_random_uuid()::text,true);
select set_config('p.localBegin',atum.matrix_local_executor_begin(current_setting('p.owner')::uuid,current_setting('p.local')::uuid,'enroll',current_setting('p.agent')::uuid,'MAC-A')::text,true);
select atum.matrix_executor_finish(current_setting('p.owner')::uuid,current_setting('p.local')::uuid,(current_setting('p.localBegin')::jsonb->>'operationId')::uuid,'LocalTest',clock_timestamp()+interval '1 hour');
insert into atum_private.matrix_executor_leases(agent,owner,executor,device,acquired_at,expires_at)
 values(current_setting('p.agent')::uuid,current_setting('p.owner')::uuid,current_setting('p.local')::uuid,'MAC-A',clock_timestamp(),clock_timestamp()+interval '1 hour');
select throws_like($q$select atum_private.agent_home_cloud_only_set(true,'must refuse')$q$,'%homes 0, moves 0, leases 1%','activation refuses held local work');
delete from atum_private.matrix_executor_leases where agent=current_setting('p.agent')::uuid;
insert into atum_private.agent_home_moves(move_id,home_id,owner_principal,agent_principal,idempotency_key,intent,status,source_kind,target_kind,target_device_service_id,expected_home_epoch,expected_placement_revision,committed_at,terminal_at)
 select gen_random_uuid(),home_id,owner_principal,agent_principal,gen_random_uuid(),'manual','committed','cloud','mac','22222222-2222-4222-8222-222222222222',home_epoch,placement_revision,clock_timestamp(),clock_timestamp() from atum_private.agent_home_placements where agent_principal=current_setting('p.agent')::uuid;
select atum_private.agent_home_cloud_only_set(true,'lease guard test');
select lives_ok($q$update atum_private.agent_home_moves set requested_at=requested_at where target_kind='mac' and status='committed'$q$,'historical committed Mac move bookkeeping remains writable');
select lives_ok($q$update atum_private.agent_home_moves set status=status where target_kind='mac' and status='committed'$q$,'unchanged historical committed status remains writable');
select lives_ok($q$update atum_private.agent_home_moves set abort_reason=abort_reason where target_kind='mac' and status='aborted'$q$,'terminal Mac move cleanup remains writable');

select throws_ok(format('insert into atum_private.matrix_executor_leases(agent,owner,executor,device,acquired_at,expires_at) values(%L::uuid,%L::uuid,%L::uuid,''MAC-A'',clock_timestamp(),clock_timestamp()+interval ''1 hour'')',current_setting('p.agent'),current_setting('p.owner'),current_setting('p.local')),'P0001','matrix_denied','local lease writer is refused after activation');
select * from finish();
rollback;
