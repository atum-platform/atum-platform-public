begin;
create extension if not exists pgtap with schema extensions;
select plan(35);

insert into auth.users(id,email,email_confirmed_at,created_at,updated_at) values
 ('11300000-0000-4000-8000-000000000001','group-pairing-owner@example.test',now(),now(),now());
insert into atum.handles(user_id,handle,display_name) values
 ('11300000-0000-4000-8000-000000000001','group-pairing-owner','Owner');
insert into atum.account_memberships(user_id,status,email_verified) values
 ('11300000-0000-4000-8000-000000000001','active',true);
update atum.execution_request_signing_keys set state='retired',retired_at=now() where state='active';
select is((select count(*)::integer from atum.execution_request_signing_keys where state='active'),0,'reproduce production without an action signing key');

create function pg_temp.register_group_device() returns jsonb language sql as $$
 select atum.register_shared_group_device('11300000-0000-4000-8000-000000000001',
  decode(repeat('11',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('33',32),'hex'),'Atum desktop','0.17.0');
$$;
update atum_private.group_runtime_settings set shared_agents_enabled=false;
select throws_ok('select pg_temp.register_group_device()','55000','feature_unavailable','disabled rollout still blocks registration');
update atum_private.group_runtime_settings set shared_agents_enabled=true;
create temporary table group_grant(body jsonb);
select lives_ok('insert into group_grant select pg_temp.register_group_device()','group registration succeeds without a computer-action signing key');
select is((select scopes from atum.device_credentials where credential_digest=decode(repeat('22',32),'hex')),
 array['shared_group','heartbeat']::text[],'the committed credential has only shared group and heartbeat scopes');
select ok(not (select body ? 'execution_request_signing_public_key' from group_grant),'no signing authority is advertised to a group device');
select ok((select execution_request_signing_key_id from atum.device_installations where id=(select (body->>'installation_id')::uuid from group_grant)) is null,'group registration does not bind a computer-action signer');
select is(atum.resolve_device_installation(decode(repeat('22',32),'hex'),'shared_group',array['11300000-0000-4000-8000-000000000001'::uuid]),
 (select (body->>'installation_id')::uuid from group_grant),'owner can resolve the registered group credential');
select is(atum.resolve_device_installation(decode(repeat('22',32),'hex'),'heartbeat',array['11300000-0000-4000-8000-000000000001'::uuid]),
 (select (body->>'installation_id')::uuid from group_grant),'existing heartbeat remains available');
select ok(atum.resolve_device_installation(decode(repeat('22',32),'hex'),'shared_group',array['11300000-0000-4000-8000-000000000002'::uuid]) is null,
 'another account cannot use this credential');
select ok(atum.resolve_device_installation(decode(repeat('22',32),'hex'),scope,array['11300000-0000-4000-8000-000000000001'::uuid]) is null,
 'group credentials cannot use personal-action scope '||scope)
 from unnest(array['claim','renew','progress','settle','propose']) scope;
select throws_ok($$select atum.claim_device_execution(decode(repeat('22',32),'hex'),'group-test',array['terminal'],'0.17.0',array['11300000-0000-4000-8000-000000000001'::uuid])$$,
 '28000','device_unauthorized','the real personal-action claim endpoint rejects the group credential');

insert into atum.assistants(id,owner_user_id,identity_id,display_name,is_default) values
 ('11300000-0000-4000-8000-000000000003','11300000-0000-4000-8000-000000000001','11300000-0000-4000-8000-000000000004','Group agent',false);
do $$ begin perform atum.bind_shared_group_agent('11300000-0000-4000-8000-000000000001',decode(repeat('22',32),'hex'),
 '11300000-0000-4000-8000-000000000003','11300000-0000-4000-8000-000000000004','binh-minh',repeat('a',64),1); end $$;
create temporary table retry_grant(body jsonb);
select lives_ok($$insert into retry_grant select atum.register_shared_group_device('11300000-0000-4000-8000-000000000001',
 decode(repeat('11',32),'hex'),decode(repeat('88',32),'hex'),decode(repeat('99',32),'hex'),'Atum desktop','0.17.0')$$,
 'registration retry succeeds without a signer');
select is((select body->>'installation_id' from retry_grant),(select body->>'installation_id' from group_grant),'retry preserves the installation identity');
select is((select scopes from atum.device_credentials where credential_digest=decode(repeat('88',32),'hex')),
 array['shared_group','heartbeat']::text[],'replacement credential retains only group and heartbeat scopes');
select is((select state::text from atum.device_credentials where credential_digest=decode(repeat('22',32),'hex')),'rotated','retry rotates the superseded credential');
select is(atum.resolve_device_installation(decode(repeat('22',32),'hex'),'heartbeat',array['11300000-0000-4000-8000-000000000001'::uuid]),
 (select (body->>'installation_id')::uuid from group_grant),'superseded credential retains heartbeat overlap only');
select ok(atum.resolve_device_installation(decode(repeat('22',32),'hex'),scope,array['11300000-0000-4000-8000-000000000001'::uuid]) is null,
 'superseded group credential cannot use '||scope)
 from unnest(array['shared_group','claim','renew','progress','settle','propose']) scope;
select is((select shared_device_id from atum.assistants where id='11300000-0000-4000-8000-000000000003'),
 (select (body->>'installation_id')::uuid from retry_grant),'existing agent binding survives registration retry');

do $$ begin perform atum.issue_device_pairing('11300000-0000-4000-8000-000000000001','Personal device',decode(repeat('44',32),'hex')); end $$;
select throws_ok($$select atum.exchange_device_pairing(decode(repeat('44',32),'hex'),decode(repeat('55',32),'hex'),decode(repeat('66',32),'hex'),
 'Personal device','0.17.0','','',decode(repeat('77',32),'hex'),array['11300000-0000-4000-8000-000000000001'::uuid])$$,
 '55000','execution_request_signing_unavailable','personal-action pairing still requires its signer');
select ok(not has_function_privilege('anon','atum.register_shared_group_device(uuid,bytea,bytea,bytea,text,text)','execute'),'anonymous callers cannot register devices');
select ok(not has_function_privilege('authenticated','atum.register_shared_group_device(uuid,bytea,bytea,bytea,text,text)','execute'),'authenticated callers use the owner-authorized service route');
select ok(not has_function_privilege('service_role','atum.exchange_device_pairing_transport_internal(bytea,bytea,bytea,text,text,text,text,bytea,uuid[])','execute'),'the raw transport remains private');
select ok(has_function_privilege('service_role','atum.register_shared_group_device(uuid,bytea,bytea,bytea,text,text)','execute'),'the service can call the authorized registration wrapper');
select ok(not has_function_privilege('atum_execution_request_authority','atum.exchange_device_pairing_transport_internal(bytea,bytea,bytea,text,text,text,text,bytea,uuid[])','execute'),'action authority cannot call the raw transport');
select is((select proconfig from pg_proc where oid='atum.register_shared_group_device(uuid,bytea,bytea,bytea,text,text)'::regprocedure),array['search_path=""']::text[],'registration retains its empty search path');
select ok((select shared_agents_enabled from atum_private.group_runtime_settings where singleton),'registration does not change rollout controls');
select * from finish();
rollback;
