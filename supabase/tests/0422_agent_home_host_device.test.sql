-- 0422: seeded split agent/host devices, authority seams and exact rollback.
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

create temporary sequence unledgered_replay_sequence;
create function pg_temp.replay() returns jsonb language plpgsql as $fn$
declare v_sequence bigint:=nextval('unledgered_replay_sequence');
  v_now bigint:=floor(extract(epoch from clock_timestamp())*1000)::bigint;
begin
  return jsonb_build_object('commandId',gen_random_uuid(),'sequence',v_sequence,'issuedAt',v_now-1000,
    'expiresAt',v_now+300000,'nonce',lpad(v_sequence::text,43,'U'));
end $fn$;

select set_config('u.owner',atum.matrix_resolve_principal('https://unledgered.test/','OWNER')->>'principal',true);
select set_config('u.agent',atum.matrix_assign_agent(current_setting('u.owner')::uuid,
  'https://unledgered.test/','agent','@agent:unledgered.test')::text,true);
select atum.matrix_human_user_record(current_setting('u.owner')::uuid,'https://unledgered.test/',
  'OWNER','@owner:unledgered.test');
select set_config('u.executor','30000000-0000-4000-8000-000000000001',true);
select set_config('u.device_a','30000000-0000-4000-8000-000000000002',true);
select set_config('u.device_b','30000000-0000-4000-8000-000000000003',true);
select set_config('u.begin',atum.matrix_local_executor_begin(current_setting('u.owner')::uuid,
  current_setting('u.executor')::uuid,'enroll',current_setting('u.agent')::uuid,'MAC-UNLEDGERED-A')::text,true);
select atum.matrix_executor_finish(current_setting('u.owner')::uuid,current_setting('u.executor')::uuid,
  (current_setting('u.begin')::jsonb->>'operationId')::uuid,'UnledgeredA',clock_timestamp()+interval '1 hour');

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('u.device_a')::uuid,current_setting('u.owner')::uuid,'Unledgered A','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:unledgered.test',current_setting('u.begin')::jsonb->>'deviceId',
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('61',91),'hex'),decode(repeat('62',91),'hex'))) keys(identity_key,approval_key);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('u.device_b')::uuid,current_setting('u.owner')::uuid,'Unledgered B','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:unledgered.test','MAC-UNLEDGERED-B','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,
  array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('71',91),'hex'),decode(repeat('72',91),'hex'))) keys(identity_key,approval_key);

select set_config('u.grant',atum.matrix_executor_lease(current_setting('u.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('u.executor'),'protocol',2))::text,true);
select set_config('u.home',atum.matrix_agent_home_read(current_setting('u.owner')::uuid,
  current_setting('u.agent')::uuid)->>'homeId',true);
select set_config('u.signer',(select identity_key_id from atum_private.device_services
  where device_service_id=current_setting('u.device_a')::uuid),true);
select set_config('u.signer_b',(select identity_key_id from atum_private.device_services
  where device_service_id=current_setting('u.device_b')::uuid),true);

create function pg_temp.lease_fence() returns jsonb language sql as $fn$
  select jsonb_build_object('ownerUserId','@owner:unledgered.test',
    'agentPrincipal',current_setting('u.agent'),'homeId',current_setting('u.home'),
    'homeEpoch',p.home_epoch,'executorTerm',g.generation,'leaseId',l.token,
    'leaseExpiresAtPlatform',floor(extract(epoch from l.expires_at)*1000)::bigint)
  from atum_private.agent_home_placements p
  join atum_private.matrix_executor_leases l on l.agent=p.agent_principal
  join atum_private.cloud_lease_generations g on g.agent=p.agent_principal
  where p.home_id=current_setting('u.home')::uuid
$fn$;

create function pg_temp.operation_fence(p_operation uuid) returns jsonb language sql as $fn$
  select pg_temp.lease_fence()||jsonb_build_object('operation',
    jsonb_build_object('kind','invocation','id',p_operation))
$fn$;


-- The placement was bootstrapped in the legacy shape. Now reproduce Luna's
-- actual split: agent device has no service; host device owns the Mac service.
update atum_private.device_services set matrix_device_id='MAC-HOST-0422'
  where device_service_id=current_setting('u.device_a')::uuid;
update atum.matrix_executors set host_device='MAC-HOST-0422'
  where id=current_setting('u.executor')::uuid;

select is((select device_service::text from atum_private.agent_home_current_executor(
  current_setting('u.owner')::uuid,current_setting('u.agent')::uuid)),current_setting('u.device_a'),
  'split-device executor resolves the owner host service');
select is((select atum_private.agent_home_current_reachability(p)->>'state'
  from atum_private.agent_home_placements p where home_id=current_setting('u.home')::uuid),
  'reachable','live host lease is reachable without a readiness row');

-- Even if the agent device also maps to a different service, host wins once.
update atum_private.device_services set matrix_device_id=current_setting('u.begin')::jsonb->>'deviceId'
  where device_service_id=current_setting('u.device_b')::uuid;
select is((select count(*)::integer from atum_private.agent_home_current_executor(
  current_setting('u.owner')::uuid,current_setting('u.agent')::uuid)),1,'two candidate services never fan out');
select is((select device_service::text from atum_private.agent_home_current_executor(
  current_setting('u.owner')::uuid,current_setting('u.agent')::uuid)),current_setting('u.device_a'),
  'host service wins over the compatibility agent mapping');
update atum_private.device_services set matrix_device_id='MAC-UNLEDGERED-B'
  where device_service_id=current_setting('u.device_b')::uuid;

-- A same-named device belonging to another owner cannot supply authority.
select set_config('u.other',atum.matrix_resolve_principal('https://unledgered.test/','OTHER')->>'principal',true);
update atum_private.device_services set owner_principal=current_setting('u.other')::uuid
  where device_service_id=current_setting('u.device_a')::uuid;
select is((select count(*)::integer from atum_private.agent_home_current_executor(
  current_setting('u.owner')::uuid,current_setting('u.agent')::uuid)),0,'foreign-owner host is not resolved');
select is((select atum_private.agent_home_current_reachability(p)->>'state'
  from atum_private.agent_home_placements p where home_id=current_setting('u.home')::uuid),
  'offline','foreign-owner host cannot make this placement reachable');
update atum_private.device_services set owner_principal=current_setting('u.owner')::uuid
  where device_service_id=current_setting('u.device_a')::uuid;

-- Old agent-device shape is still supported even with an unrelated host.
update atum_private.device_services set matrix_device_id=current_setting('u.begin')::jsonb->>'deviceId'
  where device_service_id=current_setting('u.device_a')::uuid;
select is((select device_service::text from atum_private.agent_home_current_executor(
  current_setting('u.owner')::uuid,current_setting('u.agent')::uuid)),current_setting('u.device_a'),
  'legacy agent-device mapping still resolves');
select is((select atum_private.agent_home_current_reachability(p)->>'state'
  from atum_private.agent_home_placements p where home_id=current_setting('u.home')::uuid),
  'reachable','legacy mapping is still reachable');
update atum_private.device_services set matrix_device_id='MAC-HOST-0422'
  where device_service_id=current_setting('u.device_a')::uuid;

-- Rollback must restore the exact actual pre-state, including the old bug.
\ir ../rollbacks/0422_agent_home_host_device.down.sql
select is((select md5(prosrc) from pg_proc where oid=
  'atum_private.agent_home_current_executor(uuid,uuid)'::regprocedure),
  '4671762e75b2e867a094a61578bf860b','rollback executor body equals live pre-state md5');
select is((select md5(prosrc) from pg_proc where oid=
  'atum_private.agent_home_current_reachability(atum_private.agent_home_placements)'::regprocedure),
  '18029fc98429c3d8d1ccdf92ad4c9b00','rollback reachability body equals live pre-state md5');
select is((select count(*)::integer from atum_private.agent_home_current_executor(
  current_setting('u.owner')::uuid,current_setting('u.agent')::uuid)),0,'rollback restores split-device lookup failure');
select is((select atum_private.agent_home_current_reachability(p)->>'state'
  from atum_private.agent_home_placements p where home_id=current_setting('u.home')::uuid),
  'offline','rollback restores split-device offline behaviour');
\ir ../migrations/0422_agent_home_host_device.sql

select is(atum.agent_home_readiness_report(current_setting('u.owner')::uuid,current_setting('u.agent')::uuid,
  jsonb_build_object('fence',pg_temp.lease_fence(),'reportedAtLocal',1000,'powerState','awake',
    'checks',jsonb_build_object('homeAccessible',true,'runtimeUsable',true,'matrixIntakeWorking',true),
    'replay',pg_temp.replay(),'signerKeyId',current_setting('u.signer'),'signatureValid',true))->>'basis',
  'authenticated_agent_service_readiness','split-device readiness admission accepts the live host lease');
select is((select reachable from atum_private.agent_home_readiness
  where home_id=current_setting('u.home')::uuid),true,'readiness persists a ready row');
select is(atum.agent_home_authority_admit(current_setting('u.owner')::uuid,current_setting('u.agent')::uuid,
  'checkpoint',pg_temp.operation_fence(gen_random_uuid()),current_setting('u.signer'),true)->>'outcome',
  'accepted','split-device checkpoint authority is accepted');
select set_config('u.move',gen_random_uuid()::text,true);
select is(atum.agent_home_move_request(current_setting('u.owner')::uuid,current_setting('u.agent')::uuid,
  jsonb_build_object('moveId',current_setting('u.move'),'idempotencyKey',gen_random_uuid(),
    'intent','manual','target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('u.device_b')),
    'expectedHomeEpoch',1,'expectedPlacementRevision',1))->>'outcome','requested','move begins from split-device home');
select is(atum.agent_home_move_drain_ack(current_setting('u.owner')::uuid,current_setting('u.agent')::uuid,
  jsonb_build_object('moveId',current_setting('u.move'),'result','quiesced',
    'fence',pg_temp.operation_fence(gen_random_uuid()),'replay',pg_temp.replay(),
    'signerKeyId',current_setting('u.signer'),'signatureValid',true))->>'outcome',
  'draining','split-device drain acknowledgement accepts the current executor term');
-- Revoke last: the real withdrawal trigger deletes the executor lease.
update atum.matrix_executors set state='revoked' where id=current_setting('u.executor')::uuid;
select is((select count(*)::integer from atum_private.agent_home_current_executor(
  current_setting('u.owner')::uuid,current_setting('u.agent')::uuid)),0,'revoked executor remains refused');
update atum.matrix_executors set state='active' where id=current_setting('u.executor')::uuid;

select * from finish();
rollback;
