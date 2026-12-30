\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(17);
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
select col_default_is('atum_private','device_ssh_agent_keys','purpose', 'shell','database default shell');
select set_config('w.key','ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcH',true);
select set_config('w.relay','ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI',true);
select lives_ok($$select pg_temp.native(1,current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,current_setting('w.key'))$$,'legacy publication');
select is((select purpose from atum_private.device_ssh_agent_keys where agent=current_setting('w.agent')::uuid),'shell','default shell');
select lives_ok($$select atum_private.native_mac_publish_key(current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,current_setting('w.relay'),'relay')$$,'relay publication');
select is((select count(*) from atum_private.device_ssh_agent_keys where agent=current_setting('w.agent')::uuid),2::bigint,'two purposes');
select throws_ok($$select atum_private.native_mac_publish_key(current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,current_setting('w.key'),'relay')$$,'PT409','matrix_conflict','cross purpose duplicate');
select throws_ok($$select atum_private.native_mac_publish_key(current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,current_setting('w.key'),'other')$$,'P0001','matrix_invalid','invalid purpose');
select is(jsonb_array_length(atum.device_ssh_authorized_keys(current_setting('w.owner')::uuid,'{"operation":"ssh_authorized_keys","purposes":true}')),2,'two authorized purposes');
select is(atum.device_ssh_authorized_keys(current_setting('w.owner')::uuid,'{"operation":"ssh_authorized_keys"}'),
 jsonb_build_array(jsonb_build_object('agentId',current_setting('w.agent'),'publicKey',current_setting('w.key'),
 'updatedAt',(select floor(extract(epoch from updated_at)*1000) from atum_private.device_ssh_agent_keys where agent=current_setting('w.agent')::uuid and purpose='shell'))),'legacy shell-only exact response');
select throws_ok($$select atum.device_ssh_authorized_keys(current_setting('w.owner')::uuid,'{"operation":"ssh_authorized_keys","purposes":false}')$$,'P0001','matrix_invalid','opt-in requires true');
select throws_ok($$select atum.cloud_controller_ssh_publish_key('45800000-0000-4000-8000-000000000010',repeat('a',64),'45800000-0000-4000-8000-000000000011',jsonb_build_object('operation','ssh_publish_key','executorId','45800000-0000-4000-8000-000000000011','agentId',current_setting('w.agent'),'publicKey',current_setting('w.relay'),'purpose','relay'))$$,'P0001','matrix_invalid','controller cannot publish relay');
select lives_ok($$select atum.host_native_mac_publish_key('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,1,current_setting('w.relay'),'relay')$$,'host bridge can publish relay');
update atum_private.agent_runtime set computer=gen_random_uuid() where agent=current_setting('w.agent')::uuid;
select is((select count(*) from atum_private.device_ssh_agent_keys where agent=current_setting('w.agent')::uuid),0::bigint,'move withdraws both purposes');
update atum_private.agent_runtime set computer='45800000-0000-4000-8000-000000000001' where agent=current_setting('w.agent')::uuid;
-- Repopulate after the move so retirement independently proves withdrawal.
select pg_temp.native(1,current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,current_setting('w.key'));
select atum_private.native_mac_publish_key(current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,current_setting('w.relay'),'relay');
delete from atum_private.agent_runtime where agent=current_setting('w.agent')::uuid;
select is((select count(*) from atum_private.device_ssh_agent_keys where agent=current_setting('w.agent')::uuid),0::bigint,'retirement withdraws both purposes');
select * from finish();
rollback;
