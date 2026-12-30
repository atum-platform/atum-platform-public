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
select is(pg_temp.native()->'deviceServices'->0->'nativeSsh'->>'host',
 'mac-0123456789abcdef0123456789abcdef.atumplatform.com','host bridge carries first-level prepared hostname');
update atum_private.mac_route_settings set host_prefix='desk-',host_suffix='.example.net';
select ok(not ((pg_temp.native()->'deviceServices'->0) ? 'nativeSsh'),'settings change hides old route');
update atum_private.device_services set ssh_host='desk-0123456789abcdef0123456789abcdef.example.net';
select is(pg_temp.native()->'deviceServices'->0->'nativeSsh'->>'host',
 'desk-0123456789abcdef0123456789abcdef.example.net','host bridge follows SQL hostname settings');
update atum_private.device_services set scopes=array['files'];
select ok(not ((pg_temp.native()->'deviceServices'->0) ? 'nativeSsh'),'host bridge retains terminal scope gate');
update atum_private.device_services set scopes=array['terminal'];
update atum_private.mac_routes set state='teardown_pending';
select ok(not ((pg_temp.native()->'deviceServices'->0) ? 'nativeSsh'),'host bridge retains teardown withdrawal');
select throws_ok($$select pg_temp.native(0)$$,'P0001','runtime_binding_invalid','stale generation');
select throws_ok($$select pg_temp.native(1,gen_random_uuid())$$,'P0001','runtime_binding_invalid','cross owner');
select throws_ok($$select pg_temp.native(1,current_setting('w.owner')::uuid,gen_random_uuid())$$,'P0001','runtime_binding_invalid','unbound agent');
select set_config('w.key','ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcH',true);
create temp table published as select pg_temp.native(1,current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,current_setting('w.key')) as data;
select is((select data->>'publicKey' from published),current_setting('w.key'),'real SSH bytes published');
select is(pg_temp.native(1,current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,current_setting('w.key')),(select data from published),'idempotent publish');
select throws_ok($$select pg_temp.native(1,current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,'-----BEGIN OPENSSH PRIVATE KEY-----')$$,'P0001','matrix_invalid','private key refused');
select throws_ok($$select pg_temp.native(1,gen_random_uuid(),current_setting('w.agent')::uuid,current_setting('w.key'))$$,'P0001','runtime_binding_invalid','cross owner publish refused');
select throws_ok($$select pg_temp.native(1,current_setting('w.owner')::uuid,gen_random_uuid(),current_setting('w.key'))$$,'P0001','runtime_binding_invalid','unbound publish refused');
savepoint binding;
update atum_private.agent_runtime set desired='stopped';
select throws_ok($$select pg_temp.native()$$,'P0001','runtime_binding_invalid','stopped refused');
rollback to binding;
update atum_private.agent_runtime_hosts set incarnation=gen_random_uuid();
select throws_ok($$select pg_temp.native()$$,'P0001','runtime_host_denied','stale host');
rollback to binding;
-- Both SQL entry points enforce owner audience independently of Python.
alter table atum_private.agent_runtime drop constraint agent_runtime_audience_check;
update atum_private.agent_runtime set audience='company' where agent=current_setting('w.agent')::uuid;
select throws_ok($$select pg_temp.native()$$,'P0001','runtime_binding_invalid','non-owner list refused');
select throws_ok($$select pg_temp.native(1,current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,current_setting('w.key'))$$,'P0001','runtime_binding_invalid','non-owner publication refused');
rollback to binding;
select is(jsonb_array_length(atum.device_ssh_authorized_keys(current_setting('w.owner')::uuid,'{"operation":"ssh_authorized_keys"}')),1,'published binding authorized');
update atum_private.agent_runtime set computer=gen_random_uuid(),incarnation=gen_random_uuid() where agent=current_setting('w.agent')::uuid;
select is(jsonb_array_length(atum.device_ssh_authorized_keys(current_setting('w.owner')::uuid,'{"operation":"ssh_authorized_keys"}')),0,'move excludes old key before new host publishes');
select is((select count(*) from atum_private.device_ssh_agent_keys where agent=current_setting('w.agent')::uuid),0::bigint,'move deletes key');
rollback to binding;
-- A stale persisted row is still excluded if transition cleanup was bypassed.
alter table atum_private.agent_runtime disable trigger native_mac_key_withdraw;
update atum_private.agent_runtime set incarnation=gen_random_uuid() where agent=current_setting('w.agent')::uuid;
select is(jsonb_array_length(atum.device_ssh_authorized_keys(current_setting('w.owner')::uuid,'{"operation":"ssh_authorized_keys"}')),0,'read filter excludes stale binding');
rollback to binding;
select ok(has_function_privilege('service_role',f,'execute'),'service callable '||f) from unnest(array[
 'atum.host_native_mac_list(uuid,uuid,text,uuid,uuid,bigint)',
 'atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text)']) f;
select ok(not has_function_privilege(r,f,'execute'),r||' denied '||f) from unnest(array['anon','authenticated']) r cross join unnest(array[
 'atum.host_native_mac_list(uuid,uuid,text,uuid,uuid,bigint)',
 'atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text)',
 'atum_private.native_mac_list(uuid)','atum_private.native_mac_publish_key(uuid,uuid,text)']) f;
select * from finish();
rollback;
