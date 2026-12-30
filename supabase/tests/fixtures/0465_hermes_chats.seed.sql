select set_config('ch.owner',atum.matrix_resolve_principal('https://chats.invalid','CHATOWNER')->>'principal',true);
select set_config('ch.agent',atum.matrix_assign_agent(current_setting('ch.owner')::uuid,'https://chats.invalid','CHATAGENT','@agent:chats.invalid')::text,true);
insert into atum_private.cloud_controllers(id,capacity) values('46500000-0000-4000-8000-000000000010',10);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
 values('46500000-0000-4000-8000-000000000011',current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'CHATDEVICE',gen_random_uuid(),'active');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
 values(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'cloud','46500000-0000-4000-8000-000000000011','46500000-0000-4000-8000-000000000010',gen_random_uuid(),repeat('d',64),1,'active','trusted');
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
 values(current_setting('ch.agent')::uuid,current_setting('ch.owner')::uuid,'hermes',1,'46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004','hermes:test','/agents/chats','opaque');
select atum.agent_runtime_host_register('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64));
do $$ begin perform set_config('ch.credential',atum.agent_runtime_start('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.agent')::uuid,'owner',1)->>'credential',true); end $$;
