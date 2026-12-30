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

insert into atum_private.drive_mappings(principal,issuer,subject,opencloud_user_id,personal_space_id,state)
values(current_setting('w.owner')::uuid,'https://w3.invalid','01HZZZZZZZZZZZZZZZZZZZZZZA','person-a','storage$personal-a','active');
create function pg_temp.mint(g bigint default 1,o uuid default current_setting('w.owner')::uuid)
returns jsonb language sql as $$
select atum.host_drive_token_mint('45800000-0000-4000-8000-000000000001',
'45800000-0000-4000-8000-000000000002',repeat('a',64),o,current_setting('w.agent')::uuid,g)
$$;
create temp table issued as select pg_temp.mint() as data;
select is((select array_agg(k order by k) from issued,jsonb_object_keys(data) k),
 array['expires_at','owner','token','url'],'exact host response');
select ok((select data->>'token' ~ '^atd1_[a-f0-9]{64}$' from issued),'random 256 bit token');
select ok((select (data->>'expires_at')::numeric-extract(epoch from clock_timestamp()) between 60 and 3600 from issued),'TTL bounded');
select is((select data->>'url' from issued),'https://drive.atumplatform.com/dav/spaces/storage$personal-a/','fixed personal root');
select is((select atum.drive_mount_token_verify(encode(extensions.digest(data->>'token','sha256'),'hex'))->>'userId' from issued),'person-a','verify binds owner');
select is(atum.drive_mount_token_verify(repeat('0',64)),null::jsonb,'unknown token denied');
select lives_ok($$select pg_temp.mint()$$,'overlapping second token');
select lives_ok($$select pg_temp.mint()$$,'third issuance rotates oldest');
select is((select count(*)::integer from atum_private.drive_mount_tokens where revoked_at is null),2,'cap two live per host');
select is((select atum.drive_mount_token_verify(encode(extensions.digest(data->>'token','sha256'),'hex')) from issued),null::jsonb,'oldest token revoked');
select throws_ok($$select pg_temp.mint(0)$$,'P0001','runtime_binding_invalid','stale generation denied');
select throws_ok($$select pg_temp.mint(1,gen_random_uuid())$$,'P0001','runtime_binding_invalid','foreign owner denied');
-- Roll back each authority mutation independently to keep one valid token fixture.
create function pg_temp.live_verify() returns boolean language sql as $$
 select atum.drive_mount_token_verify(digest) is not null from atum_private.drive_mount_tokens
 where revoked_at is null order by created_at desc limit 1
$$;
savepoint authority;
update atum_private.agent_runtime_hosts set incarnation=gen_random_uuid();
select ok(not coalesce(pg_temp.live_verify(),false),'incarnation verify null');
rollback to authority;
update atum_private.agent_runtime_hosts set digest=repeat('b',64);
select ok(not coalesce(pg_temp.live_verify(),false),'host reassignment verify null');
rollback to authority;
-- Fault injection isolates the mount fence from the established remap prohibition.
alter table atum_private.drive_mappings disable trigger drive_mappings_immutable;
update atum_private.drive_mappings set personal_space_id='storage$changed' where principal=current_setting('w.owner')::uuid;
alter table atum_private.drive_mappings enable trigger drive_mappings_immutable;
select ok(not coalesce(pg_temp.live_verify(),false),'mapping change verify null');
rollback to authority;
update atum_private.drive_mappings set state='suspended' where principal=current_setting('w.owner')::uuid;
select ok(not coalesce(pg_temp.live_verify(),false),'mapping suspension verify null');
rollback to authority;
update atum.principals set state='suspended' where id=current_setting('w.owner')::uuid;
select ok(not coalesce(pg_temp.live_verify(),false),'principal state verify null');
rollback to authority;
delete from atum_private.agent_runtime_hosts;
select ok(not coalesce(pg_temp.live_verify(),false),'host deletion verify null');
rollback to authority;
delete from atum_private.drive_mappings where principal=current_setting('w.owner')::uuid;
select ok(not coalesce(pg_temp.live_verify(),false),'mapping deletion verify null');
rollback to authority;
-- Fault injection isolates the mount fence from the established remap prohibition.
alter table atum_private.drive_mappings disable trigger drive_mappings_immutable;
update atum_private.drive_mappings set opencloud_user_id='person-changed' where principal=current_setting('w.owner')::uuid;
alter table atum_private.drive_mappings enable trigger drive_mappings_immutable;
select ok(not coalesce(pg_temp.live_verify(),false),'mapping userId verify null');
rollback to authority;
update atum_private.drive_mappings set state=state where principal=current_setting('w.owner')::uuid;
update atum_private.agent_runtime_hosts set digest=digest;
select ok(pg_temp.live_verify(),'unchanged mapping and host updates preserve mount');
rollback to authority;
select set_config('w.other',atum.matrix_resolve_principal('https://w3.invalid','01HZZZZZZZZZZZZZZZZZZZZZZB')->>'principal',true);
update atum_private.drive_mount_tokens set owner=current_setting('w.other')::uuid;
select ok(not coalesce(pg_temp.live_verify(),false),'foreign owner verify null');
rollback to authority;
-- matrix_assign_agent binds the owner's existing default, so an additional agent
-- needs its own non-default registry and enrollment fixture.
select set_config('w.agent2',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('w.agent2')::uuid,'agent');
insert into atum.matrix_agents(principal,owner,issuer,mas_user,matrix_user)
 values(current_setting('w.agent2')::uuid,current_setting('w.owner')::uuid,'https://w3.invalid','w3-agent2','@w3-2:w3.invalid');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
 values(current_setting('w.owner')::uuid,current_setting('w.agent2')::uuid,gen_random_uuid(),'Second agent',false);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
 values('45800000-0000-4000-8000-000000000012',current_setting('w.owner')::uuid,current_setting('w.agent2')::uuid,'W3SECOND',gen_random_uuid(),'active');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
 values(current_setting('w.owner')::uuid,current_setting('w.agent2')::uuid,'cloud','45800000-0000-4000-8000-000000000012','45800000-0000-4000-8000-000000000010',gen_random_uuid(),repeat('e',64),1,'active','trusted');
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
 select current_setting('w.agent2')::uuid,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding
 from atum_private.agent_runtime where agent=current_setting('w.agent')::uuid;
insert into atum_private.agent_runtime_placement_hosts(computer,capacity,enabled,image,home_root,credential_binding)
 values('45800000-0000-4000-8000-000000000001',10,true,'hermes:test','/agents','opaque');
insert into atum_private.agent_runtime_placements(agent,owner,computer,disclosure_version,state)
 values(current_setting('w.agent2')::uuid,current_setting('w.owner')::uuid,'45800000-0000-4000-8000-000000000001',1,'active');
savepoint second_host;
select atum.agent_runtime_host_register('45800000-0000-4000-8000-000000000003','45800000-0000-4000-8000-000000000004',repeat('c',64));
update atum_private.agent_runtime set computer='45800000-0000-4000-8000-000000000003',incarnation='45800000-0000-4000-8000-000000000004'
 where agent=current_setting('w.agent2')::uuid;
select lives_ok($$select atum.host_drive_token_mint('45800000-0000-4000-8000-000000000003','45800000-0000-4000-8000-000000000004',repeat('c',64),current_setting('w.owner')::uuid,current_setting('w.agent2')::uuid,1)$$,'second computer has independent cap');
select is((select count(*)::integer from atum_private.drive_mount_tokens where revoked_at is null and computer='45800000-0000-4000-8000-000000000001'),2,'first computer retains both live credentials');
rollback to second_host;
update atum_private.agent_runtime set desired='stopped',generation=generation+1 where agent=current_setting('w.agent')::uuid;
select ok(pg_temp.live_verify(),'second runtime keeps shared mount alive');
update atum_private.agent_runtime set desired='running' where agent=current_setting('w.agent')::uuid;
select ok(pg_temp.live_verify(),'agent restart preserves shared mount');
update atum_private.agent_runtime set owner=(atum.matrix_resolve_principal('https://w3.invalid','01HZZZZZZZZZZZZZZZZZZZZZZB')->>'principal')::uuid;
select ok(not coalesce(pg_temp.live_verify(),false),'owner change revokes shared mount');

rollback to authority;
-- One reference time: two clock_timestamp() calls could push expires_at past created_at+3600s (check constraint).
update atum_private.drive_mount_tokens set created_at=now()-interval '2 hours',expires_at=now()-interval '90 minutes';
select is((select atum.drive_mount_token_verify(digest) from atum_private.drive_mount_tokens limit 1),null::jsonb,'expiry immediate');
select pg_temp.mint();
select atum.drive_mount_token_revoke(current_setting('w.owner')::uuid);
select ok(not exists(select 1 from atum_private.drive_mount_tokens where revoked_at is null),'explicit disconnect revokes');
select pg_temp.mint();
update atum_private.agent_runtime set desired='stopped' where agent=current_setting('w.agent')::uuid;
select ok(exists(select 1 from atum_private.drive_mount_tokens where revoked_at is null),'single runtime stop preserves credential');
select is((select atum.drive_mount_token_verify(digest) from atum_private.drive_mount_tokens where revoked_at is null limit 1),null::jsonb,'no running runtime denies verify');
update atum_private.agent_runtime set desired='running' where agent=current_setting('w.agent')::uuid;
select ok((select atum.drive_mount_token_verify(digest) is not null from atum_private.drive_mount_tokens where revoked_at is null limit 1),'restart permits retained credential');
select pg_temp.mint();
update atum_private.agent_runtime_hosts set digest=repeat('b',64) where computer='45800000-0000-4000-8000-000000000001';
select ok(not exists(select 1 from atum_private.drive_mount_tokens where revoked_at is null),'host reassignment revokes');
update atum_private.agent_runtime_hosts set digest=repeat('a',64) where computer='45800000-0000-4000-8000-000000000001';
select pg_temp.mint();
update atum_private.drive_mappings set state='suspended' where principal=current_setting('w.owner')::uuid;
select ok(not exists(select 1 from atum_private.drive_mount_tokens where revoked_at is null),'Drive disconnect fences');
update atum_private.drive_mappings set state='active' where principal=current_setting('w.owner')::uuid;
select pg_temp.mint();
update atum.principals set state='suspended' where id=current_setting('w.owner')::uuid;
-- Isolate the explicit erasure hook after the principal-state fence has run.
update atum_private.drive_mount_tokens set revoked_at=null;
select lives_ok($$select atum_private.operator_erase_account_provider_location_state(current_setting('w.owner')::uuid)$$,'existing owner erasure chain');
select ok(not exists(select 1 from atum_private.drive_mount_tokens ),'owner erasure deletes');
select ok(not has_function_privilege('service_role','atum.host_drive_token_mint(uuid,uuid,text,uuid,uuid,bigint)','execute'),'service role cannot mint');
select ok(has_function_privilege('atum_drive_ingress','atum.drive_mount_token_verify(text)','execute'),'ingress verifier');
select ok(not has_function_privilege('atum_drive_ingress','atum.host_drive_token_mint(uuid,uuid,text,uuid,uuid,bigint)','execute'),'ingress cannot mint');
select ok(not has_function_privilege('authenticated','atum.drive_mount_token_verify(text)','execute'),'client cannot verify');
select ok(not has_table_privilege('service_role','atum_private.drive_mount_tokens','select,insert,update,delete'),'table custody RPC only');
select ok(not has_table_privilege('authenticated','atum_private.drive_mount_tokens','select,insert,update,delete'),'client cannot read/write server columns');
select * from finish();
rollback;
