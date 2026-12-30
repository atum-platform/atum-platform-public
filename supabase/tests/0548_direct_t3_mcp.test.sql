\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

select set_config('w.owner', atum.matrix_resolve_principal('https://work.test','MCP-OWNER')->>'principal', true);
select set_config('w.other', atum.matrix_resolve_principal('https://work.test','MCP-OTHER')->>'principal', true);
select set_config('w.a1', atum.matrix_assign_agent(current_setting('w.owner')::uuid,
  'https://work.test','mcp-agent','@mcp-agent:work.test')::text, true);
select set_config('w.dev', 'd1000000-0000-4000-8000-000000000001', true);
select set_config('w.foreign', 'd2000000-0000-4000-8000-000000000001', true);
select set_config('w.expiry', (floor(extract(epoch from clock_timestamp())*1000)::bigint + 600000)::text, true);

-- Isolate direct MCP custody from Work relay enrollment and Work subscription state.
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select case when i=18 then current_setting('w.foreign')::uuid else
  ('d1000000-0000-4000-8000-'||lpad(i::text,12,'0'))::uuid end,
  case when i=18 then current_setting('w.other')::uuid else current_setting('w.owner')::uuid end,
  'MacBook Pro','26.6.2',k,atum_private.key_id(k),k,atum_private.key_id(k),'@mcp:work.test','MCPMAC'||i,
  repeat('a',43),1,array['terminal'],array['fixture'],'active'
from generate_series(1,18) i
cross join lateral (select repeat('a',89)::bytea || int2send(i::smallint) as k) keys;

insert into atum_private.cloud_controllers(id,capacity) values ('45900000-0000-4000-8000-000000000010',10);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
  values ('45900000-0000-4000-8000-000000000011',current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,'WSUBX',gen_random_uuid(),'active');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
  values (current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,'cloud','45900000-0000-4000-8000-000000000011','45900000-0000-4000-8000-000000000010',gen_random_uuid(),repeat('d',64),1,'active','trusted');
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
  values (current_setting('w.a1')::uuid,current_setting('w.owner')::uuid,'hermes',1,'45900000-0000-4000-8000-000000000001','45900000-0000-4000-8000-000000000002','hermes:test','/agents/w','opaque');
select atum.agent_runtime_host_register('45900000-0000-4000-8000-000000000001','45900000-0000-4000-8000-000000000002',repeat('a',64));
select set_config('w.cred',atum.agent_runtime_start('45900000-0000-4000-8000-000000000001','45900000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.a1')::uuid,'owner',1)->>'credential',true);


create function pg_temp.store(p_owner text, p_device uuid, p_sealed text, p_expires bigint default current_setting('w.expiry')::bigint)
returns jsonb language sql as $$
  select atum.device_service_work_t3_mcp_set(current_setting(p_owner)::uuid,p_device,'https://mac.test/mcp',p_sealed,7,p_expires)
$$;
create function pg_temp.clear(p_owner text, p_device text) returns jsonb language sql as $$
  select atum.device_service_work_t3_mcp_clear(current_setting(p_owner)::uuid,current_setting(p_device)::uuid)
$$;
create function pg_temp.sealed(p_dummy text) returns text language sql as $$
  select 'v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||p_dummy
$$;
create function pg_temp.servers() returns jsonb language sql as $$
  select atum.agent_runtime_t3_mcp_servers(current_setting('w.cred'))->'servers'
$$;

select is(pg_temp.servers(),'[]'::jsonb,'owner starts with no published servers');
select throws_ok($q$select pg_temp.store('w.other',current_setting('w.dev')::uuid,pg_temp.sealed('aa'))$q$,
  'P0001','matrix_not_found','another owner cannot set this Mac');
select throws_ok($q$select pg_temp.clear('w.other','w.dev')$q$,'P0001','matrix_not_found','another owner cannot clear this Mac');
select throws_ok($q$select pg_temp.store('w.owner',current_setting('w.dev')::uuid,pg_temp.sealed('aa'),1)$q$,
  'P0001','matrix_invalid','expired write refused');
select is(pg_temp.store('w.owner',current_setting('w.dev')::uuid,pg_temp.sealed('aa')),
  jsonb_build_object('deviceServiceId',current_setting('w.dev'),'expiresAt',current_setting('w.expiry')::bigint),
  'set acknowledges only device and expiry');

select pg_temp.store('w.other',current_setting('w.foreign')::uuid,pg_temp.sealed('bb'));
select is(pg_temp.servers(),jsonb_build_array(jsonb_build_object(
  'deviceServiceId',current_setting('w.dev'),'url','https://mac.test/mcp','expiresAt',current_setting('w.expiry')::bigint,
  'keyVersion',7,'sealedCredential',pg_temp.sealed('aa'))),'runtime gets only its owner Mac as ciphertext');
select pg_temp.store('w.owner',current_setting('w.dev')::uuid,pg_temp.sealed(repeat('x',10923)));
select is(pg_temp.servers()->0->>'sealedCredential',pg_temp.sealed(repeat('x',10923)),
  'maximum-size envelope replaces the existing row');
select is(pg_temp.clear('w.owner','w.dev'),jsonb_build_object('deviceServiceId',current_setting('w.dev')),'clear acknowledges the device');
select is(pg_temp.clear('w.owner','w.dev'),jsonb_build_object('deviceServiceId',current_setting('w.dev')),'clear is idempotent');
select is(pg_temp.servers(),'[]'::jsonb,'cleared server disappears');

select count(pg_temp.store('w.owner',device_service_id,pg_temp.sealed('cc')))
from atum_private.device_services where owner_principal=current_setting('w.owner')::uuid;
select is(jsonb_array_length(pg_temp.servers()),16,'at most sixteen servers');
update atum_private.device_service_work_t3_mcp set expires_at_ms=1 where device_service_id=current_setting('w.dev')::uuid;
select is(jsonb_array_length(pg_temp.servers()),16,'expired row excluded before applying the limit');
select ok(not (pg_temp.servers() @> jsonb_build_array(jsonb_build_object('deviceServiceId',current_setting('w.dev')))),
  'expired device not returned');
select atum.device_service_revoke(current_setting('w.owner')::uuid,'d1000000-0000-4000-8000-000000000002');
select set_config('w.revoked','d1000000-0000-4000-8000-000000000002',true);
select ok(not exists(select 1 from atum_private.device_service_work_t3_mcp
  where device_service_id=current_setting('w.revoked')::uuid),'device revoke deletes the credential');
select is(pg_temp.clear('w.owner','w.revoked'),jsonb_build_object('deviceServiceId',current_setting('w.revoked')),
  'clearing an owned revoked device is a no-op success');
select throws_ok($q$select pg_temp.clear('w.other','w.revoked')$q$,
  'P0001','matrix_not_found','another owner cannot clear a revoked Mac');
select is(jsonb_array_length(pg_temp.servers()),15,'runtime no longer sees revoked device');
select throws_ok($q$select pg_temp.store('w.owner',current_setting('w.revoked')::uuid,pg_temp.sealed('dd'))$q$,
  'P0001','matrix_denied','revoked device cannot republish');
select throws_ok($q$select atum.agent_runtime_t3_mcp_servers('wrong')$q$,
  'P0001','runtime_credential_denied','invalid runtime bearer refused');
update atum_private.agent_runtime_credentials set expires_at=clock_timestamp()-interval '1 second'
where agent=current_setting('w.a1')::uuid;
select throws_ok($q$select pg_temp.servers()$q$,'P0001','runtime_credential_denied','expired runtime bearer refused');

select ok(not has_function_privilege('authenticated','atum.agent_runtime_t3_mcp_servers(text)','execute')
  and not has_function_privilege('authenticated','atum.device_service_work_t3_mcp_set(uuid,uuid,text,text,integer,bigint)','execute')
  and not has_function_privilege('anon','atum.device_service_work_t3_mcp_clear(uuid,uuid)','execute')
  and not has_table_privilege('service_role','atum_private.device_service_work_t3_mcp','select'),
  'client roles have no RPC execute and service role cannot select the private table');
select ok(to_regprocedure('atum.agent_runtime_native_work_enrollments(text)') is null
  and to_regprocedure('atum.host_native_t3_session_put(text,jsonb)') is null
  and to_regprocedure('atum.host_native_t3_session_take(text)') is null
  and to_regclass('atum_private.host_native_t3_sessions') is null,'retired SQL authority is gone');
\ir fixtures/0467_company_host.seed.sql
select is(atum.agent_runtime_credential_check('d0-company-runtime')->>'audience','company',
  'company fixture has a live non-owner runtime bearer');
select throws_ok($q$select atum.agent_runtime_t3_mcp_servers('d0-company-runtime')$q$,
  'P0001','runtime_ineligible','company runtime denied by the read RPC');
select * from finish();
rollback;
