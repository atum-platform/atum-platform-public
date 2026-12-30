\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select has_function('atum','host_bridge_start','durable start exists');
select has_function('atum','host_bridge_lease','lease exists');
select has_function('atum','host_alert_record','alert exists');
select set_config('w.owner',atum.matrix_resolve_principal('https://w3.invalid','01HZZZZZZZZZZZZZZZZZZZZZZA')->>'principal',true);
select set_config('w.agent',atum.matrix_assign_agent(current_setting('w.owner')::uuid,'https://w3.invalid','w3-agent','@w3:w3.invalid')::text,true);
insert into atum_private.cloud_controllers(id,capacity) values('45800000-0000-4000-8000-000000000010',10);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
 values('45800000-0000-4000-8000-000000000011',current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,'W3',gen_random_uuid(),'active');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
 values(current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,'cloud','45800000-0000-4000-8000-000000000011','45800000-0000-4000-8000-000000000010',gen_random_uuid(),repeat('d',64),1,'active','trusted');
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
 values(current_setting('w.agent')::uuid,current_setting('w.owner')::uuid,'hermes',1,'45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002','hermes:test','/agents/w3','opaque');
select atum.agent_runtime_host_register('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64));

create function pg_temp.native(g bigint default 1,o uuid default current_setting('w.owner')::uuid,a uuid default current_setting('w.agent')::uuid,k text default null)
returns jsonb language plpgsql as $$
begin
 if k is null then return atum.host_native_mac_list('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),o,a,g); end if;
 return atum.host_native_mac_publish_key('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),o,a,g,k);
end $$;
select is(pg_temp.native(),' {"deviceServices":[]}'::jsonb,'bound empty list');
select is(pg_temp.native(),atum_private.native_mac_list(current_setting('w.owner')::uuid),'same native serializer');

-- Exercise 0514's shared list against 0513 settings and journal authority.
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
 identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
 matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,
 ssh_host,ssh_user,ssh_host_key,ssh_epoch,ssh_state,ssh_updated_at)
select 'b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c',current_setting('w.owner')::uuid,'MacBook Pro','26.6.2',
 k,atum_private.key_id(k),k,atum_private.key_id(k),'@w3:w3.invalid','W3MAC',
 'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['fixture'],'active',
 'mac-0123456789abcdef0123456789abcdef.atumplatform.com','NM','ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcH',1,'active',now()
from (select atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg') k) fixture;
insert into atum_private.mac_routes(device,owner,label,tunnel_id,dns_id,state)
values('b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c',current_setting('w.owner')::uuid,'0123456789abcdef0123456789abcdef',
 '00000000-0000-4000-8000-000000000001',repeat('a',32),'prepared');

-- A second approved Mac has independent keys even when its UUID sorts first.
insert into atum_private.device_services
select (jsonb_populate_record(null::atum_private.device_services,to_jsonb(d)||jsonb_build_object(
 'device_service_id','00000000-0000-4000-8000-000000000099','matrix_device_id','MAC2',
 'identity_key_spki','\x'||encode(set_byte(identity_key_spki,90,1),'hex'),
 'identity_key_id',atum_private.key_id(set_byte(identity_key_spki,90,1)),
 'approval_key_spki','\x'||encode(set_byte(approval_key_spki,90,2),'hex'),
 'approval_key_id',atum_private.key_id(set_byte(approval_key_spki,90,2)),
 'ssh_host','mac-22222222222222222222222222222222.atumplatform.com'))).* from atum_private.device_services d;
insert into atum_private.mac_routes(device,owner,label,tunnel_id,dns_id,state)
values('00000000-0000-4000-8000-000000000099',current_setting('w.owner')::uuid,'22222222222222222222222222222222',
 '00000000-0000-4000-8000-000000000002',repeat('b',32),'prepared');
create function pg_temp.publish(device uuid,epoch integer default 1,key text default 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcH') returns jsonb language sql as $$
 select atum.host_native_mac_publish_key('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),
 current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,1,
 key,'shell',device,epoch);
$$;
create function pg_temp.keys(device uuid,epoch integer default 1) returns jsonb language sql as $$
 select atum.device_ssh_authorized_keys(current_setting('w.owner')::uuid,jsonb_build_object('operation','ssh_authorized_keys','deviceServiceId',device,'enrollmentEpoch',epoch));
$$;
set local role service_role;
select pg_temp.publish('b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c')->>'agentId' as published_agent \gset
select jsonb_array_length(pg_temp.keys('b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c')) as target_keys \gset
reset role;
select is(:'published_agent'::text,current_setting('w.agent'),'service role publishes to the explicit target');
select is(:target_keys,1,'service role reads the single target key');
select is(jsonb_array_length(pg_temp.keys('00000000-0000-4000-8000-000000000099')),0,'second Mac never receives first Mac key');
select lives_ok($q$select pg_temp.publish('00000000-0000-4000-8000-000000000099',1,
 'ssh-ed25519 '||encode(set_byte(decode('AAAAC3NzaC1lZDI1NTE5AAAAIAcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcH','base64'),50,8),'base64'))$q$,'second Mac receives its independent key');
savepoint foreign_device;
update atum_private.device_services set owner_principal=(atum.matrix_resolve_principal('https://w3.invalid','FOREIGN-OWNER')->>'principal')::uuid
 where device_service_id='00000000-0000-4000-8000-000000000099';
select throws_ok($$select pg_temp.publish('00000000-0000-4000-8000-000000000099')$$,'P0001','matrix_denied','registered foreign-owner device denied');
select throws_ok($$select pg_temp.keys('00000000-0000-4000-8000-000000000099')$$,'P0001','matrix_denied','registered foreign-owner key read denied');
rollback to foreign_device;
select throws_ok($$select pg_temp.publish('00000000-0000-4000-8000-000000000098')$$,'P0001','matrix_denied','foreign or missing device denied');
select throws_ok($$select pg_temp.publish('b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c',2)$$,'P0001','matrix_denied','stale epoch denied');
select throws_ok($$select pg_temp.keys('b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c',2)$$,'P0001','matrix_denied','wrong enrollment epoch key read denied');
select throws_ok($$select atum.device_ssh_authorized_keys(current_setting('w.owner')::uuid,'{"operation":"ssh_authorized_keys"}')$$,'P0001','matrix_invalid','ambiguous owner-wide projection denied');
select throws_ok($$select atum_private.native_mac_publish_key(current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,'unused','shell')$$,'P0001','matrix_invalid','legacy publication cannot restore owner-wide authority');
update atum_private.device_services set ssh_state='revoked' where device_service_id='b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c';
select is(jsonb_array_length(pg_temp.keys('b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c')),0,'SSH revoke withdraws projection');
select throws_ok($$select pg_temp.publish('b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c')$$,'P0001','matrix_denied','revoked route cannot mint');
select is(jsonb_array_length(pg_temp.keys('00000000-0000-4000-8000-000000000099')),1,'revoking A leaves B usable');
update atum_private.mac_routes set state='prepared' where device='b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c';
update atum_private.device_services set ssh_state='active' where device_service_id='b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c';
select is(jsonb_array_length(pg_temp.keys('b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c')),0,'SSH re-enrollment does not restore revoked keys');
select ok(not has_function_privilege('authenticated','atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer)','EXECUTE'),'authenticated cannot mint');
set local role service_role;
select lives_ok($$select atum.host_native_mac_list('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,1)$$,'service role can read its bound list');
reset role;
select * from finish();
rollback;
