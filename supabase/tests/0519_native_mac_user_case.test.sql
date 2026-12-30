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
 'mac-0123456789abcdef0123456789abcdef.atumplatform.com','owner','ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcH',1,'active',now()
from (select atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg') k) fixture;
insert into atum_private.mac_routes(device,owner,label,tunnel_id,dns_id,state)
values('b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c',current_setting('w.owner')::uuid,'0123456789abcdef0123456789abcdef',
 '00000000-0000-4000-8000-000000000001',repeat('a',32),'prepared');

create temporary table ssh_input as select jsonb_build_object('operation','ssh_enroll',
 'deviceServiceId','b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c','enrollmentEpoch',1,
 'host','mac-0123456789abcdef0123456789abcdef.atumplatform.com','user','NM',
 'hostKey','ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcH') body;
select is(atum.device_ssh_enroll(current_setting('w.owner')::uuid,(select body from ssh_input))->'nativeSsh'->>'user','NM','real NM enrolls without normalization');
select is(pg_temp.native()->'deviceServices'->0->'nativeSsh'->>'user','NM','bound host list retains NM');
select is(pg_temp.native()->'deviceServices'->0->'nativeSsh'->>'knownHost',(select body->>'hostKey' from ssh_input),'host-key pin unchanged');
select is((select ssh_user from atum_private.device_services where device_service_id='b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c'),'NM','stored account is exact case');
select lives_ok(format('select atum.device_ssh_enroll(%L,%L)',current_setting('w.owner'),body||jsonb_build_object('user',u)),'valid narrow user: '||u)
from ssh_input cross join unnest(array['A','_A','Nm_01-test',repeat('N',32)]) u;
select throws_ok(format('select atum.device_ssh_enroll(%L,%L)',current_setting('w.owner'),body||jsonb_build_object('user',u)),
 'P0001','matrix_invalid','malformed account refused: '||quote_literal(u))
from ssh_input cross join unnest(array['','1NM','-NM','NM ',' NM',E'NM\n',E'NM\r',E'NM\tX','NM;id','NM@host','NM/foo','N.M','NÉ','ＮＭ',repeat('N',33)]) u;
select throws_ok(format('update atum_private.device_services set ssh_user=%L',u),
 '23514',null,'table constraint also refuses malformed account: '||quote_literal(u))
from unnest(array['','1NM','-NM','NM ',E'NM\n','NM;id','NM@host','NÉ',repeat('N',33)]) u;
select throws_ok($$select atum.device_ssh_enroll(current_setting('w.owner')::uuid,(select body||'{"user":null}' from ssh_input))$$,'P0001','matrix_invalid','null user refused');
select throws_ok($$select atum.device_ssh_enroll(current_setting('w.owner')::uuid,(select body||'{"user":true}' from ssh_input))$$,'P0001','matrix_invalid','boolean user refused instead of coerced');
select throws_ok($$select atum.device_ssh_enroll(current_setting('w.owner')::uuid,(select body||'{"enrollmentEpoch":2}' from ssh_input))$$,'PT409','matrix_conflict','stale epoch refused');
select throws_ok($$select atum.device_ssh_enroll(current_setting('w.owner')::uuid,(select body||'{"deviceServiceId":"b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1d"}' from ssh_input))$$,'P0001','matrix_not_found','sibling device refused');
select throws_ok($$select pg_temp.native(2)$$,'P0001','runtime_binding_invalid','host generation still bound');
select throws_ok($$select atum.device_ssh_enroll((atum.matrix_resolve_principal('https://w3.invalid','other')->>'principal')::uuid,(select body from ssh_input))$$,'P0001','matrix_not_found','another account cannot enroll NM on this device');
select throws_ok($$select atum.device_ssh_enroll(current_setting('w.owner')::uuid,(select body||'{"hostKey":"ssh-ed25519 invalid"}' from ssh_input))$$,'P0001','matrix_invalid','malformed host pin refused');
select ok(not has_function_privilege('authenticated','atum.device_ssh_enroll(uuid,jsonb)','EXECUTE') and not has_function_privilege('anon','atum.device_ssh_enroll(uuid,jsonb)','EXECUTE'),'client execution grants remain closed');
update atum_private.device_services set scopes=array['files'];
select throws_ok($$select atum.device_ssh_enroll(current_setting('w.owner')::uuid,(select body from ssh_input))$$,'P0001','matrix_denied','NM cannot bypass terminal eligibility');
select ok(not (pg_temp.native()->'deviceServices'->0 ? 'nativeSsh'),'ineligible route hidden');
update atum_private.device_services set scopes=array['terminal'];
update atum_private.mac_routes set state='pending';
select throws_ok($$select atum.device_ssh_enroll(current_setting('w.owner')::uuid,(select body from ssh_input))$$,'P0001','matrix_denied','NM cannot bypass prepared host');
select * from finish();
rollback;
