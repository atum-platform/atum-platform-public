-- Seeded managed-home lease contract and exact down/up proof.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select set_config('u.owner',atum.matrix_resolve_principal('https://lease-0423.test/','OWNER')->>'principal',true);
select set_config('u.agent',atum.matrix_assign_agent(current_setting('u.owner')::uuid,
  'https://lease-0423.test/','agent','@agent:lease-0423.test')::text,true);
select atum.matrix_human_user_record(current_setting('u.owner')::uuid,'https://lease-0423.test/',
  'OWNER','@owner:lease-0423.test');
select set_config('u.executor','30000000-0000-4000-8000-000000000001',true);
select set_config('u.device_a','30000000-0000-4000-8000-000000000002',true);
select set_config('u.device_b','30000000-0000-4000-8000-000000000003',true);
select set_config('u.begin',atum.matrix_local_executor_begin(current_setting('u.owner')::uuid,
  current_setting('u.executor')::uuid,'enroll',current_setting('u.agent')::uuid,'MAC-UNLEDGERED-A')::text,true);
select atum.matrix_executor_finish(current_setting('u.owner')::uuid,current_setting('u.executor')::uuid,
  (current_setting('u.begin')::jsonb->>'operationId')::uuid,'Lease0423A',clock_timestamp()+interval '1 hour');

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('u.device_a')::uuid,current_setting('u.owner')::uuid,'Lease0423 A','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:lease-0423.test',current_setting('u.begin')::jsonb->>'deviceId',
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('61',91),'hex'),decode(repeat('62',91),'hex'))) keys(identity_key,approval_key);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('u.device_b')::uuid,current_setting('u.owner')::uuid,'Lease0423 B','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:lease-0423.test','MAC-UNLEDGERED-B','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,
  array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('71',91),'hex'),decode(repeat('72',91),'hex'))) keys(identity_key,approval_key);

select set_config('u.grant',atum.matrix_executor_lease(current_setting('u.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('u.executor'),'protocol',2))::text,true);
select set_config('u.home',atum.matrix_agent_home_read(current_setting('u.owner')::uuid,
  current_setting('u.agent')::uuid)->>'homeId',true);

select is(current_setting('u.grant')::jsonb->>'held','true','real local executor receives a lease');
select ok(exists(select 1 from atum_private.agent_home_placements where agent_principal=current_setting('u.agent')::uuid),
  'lease bootstraps a real managed home');
select is(current_setting('u.grant')::jsonb#>>'{selection,reason}','owner_policy','managed home grant matches desktop policyGrant');
select is(current_setting('u.grant')::jsonb#>>'{selection,yield}','false','grant never requests yield');
create function pg_temp.acquire() returns jsonb language sql as $fn$
 select atum.matrix_executor_lease(current_setting('u.owner')::uuid,
   jsonb_build_object('operation','acquire','executorId',current_setting('u.executor'),'protocol',2,
     'leaseToken',current_setting('u.grant')::jsonb->>'leaseToken'))
$fn$;
create temporary table lease_contract(label text primary key, reply jsonb);
create temporary table function_before as select prosrc,pg_get_functiondef(oid) definition from pg_proc
 where oid='atum.matrix_executor_lease(uuid,jsonb)'::regprocedure;
\ir ../rollbacks/0423_executor_lease_selection_reason.down.sql
select is((select md5(prosrc) from pg_proc where oid='atum.matrix_executor_lease(uuid,jsonb)'::regprocedure),
 '5ed49cbbdc07d191282805681d486d4f','rollback restores exact live pre-state');
insert into lease_contract values ('before',pg_temp.acquire());
select is((select reply#>>'{selection,reason}' from lease_contract where label='before'),'owner_home','rollback reproduces rejected marker');
\ir ../migrations/0423_executor_lease_selection_reason.sql
insert into lease_contract values ('after',pg_temp.acquire());
select is((select md5(prosrc) from pg_proc where oid='atum.matrix_executor_lease(uuid,jsonb)'::regprocedure),
 '82a8326795d4661ba8842b652dbefda5','forward body has only audited literal repair');
select is((select pg_get_functiondef(oid) from pg_proc where oid='atum.matrix_executor_lease(uuid,jsonb)'::regprocedure),
 (select definition from function_before),'reapply preserves full definition');
select is((select reply#>>'{selection,reason}' from lease_contract where label='after'),'owner_policy','renewal uses desktop-compatible marker');
-- Renewal legitimately advances wall-clock expiry. Compare every other reply field exactly.
select is((select (reply-'expiresAt')#-'{selection,reason}' from lease_contract where label='after'),
 (select (reply-'expiresAt')#-'{selection,reason}' from lease_contract where label='before'),
 'all other response fields including token, executor, acquiredAt, generation and yield are unchanged');
select ok((select (a.reply->>'expiresAt')::numeric >= (b.reply->>'expiresAt')::numeric
 and (a.reply->>'expiresAt')::numeric-(b.reply->>'expiresAt')::numeric < 5000
 from lease_contract a,lease_contract b where a.label='after' and b.label='before'),'only normal renewal expiry advances');
select is((select reply->>'leaseToken' from lease_contract where label='after'),
 (select token::text from atum_private.matrix_executor_leases where agent=current_setting('u.agent')::uuid),'grant token equals persisted fence token');
select is((select reply#>>'{selection,generation}' from lease_contract where label='after'),
 (select generation::text from atum_private.cloud_lease_generations where agent=current_setting('u.agent')::uuid),'selection generation equals persisted executor term');
select is((select reply->>'expiresAt' from lease_contract where label='after'),
 (select floor(extract(epoch from expires_at)*1000)::text from atum_private.matrix_executor_leases where agent=current_setting('u.agent')::uuid),'expiry equals persisted fence expiry');
select * from finish();
rollback;
