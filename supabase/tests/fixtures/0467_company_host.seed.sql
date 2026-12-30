-- Synthetic native authority fixture. Caller owns the transaction/database.
select set_config('d0.issuer','https://company-host.invalid',false);
select set_config('d0.owner',atum.matrix_resolve_principal(current_setting('d0.issuer'),'D0OWNER')->>'principal',false);
select set_config('d0.member',atum.matrix_resolve_principal(current_setting('d0.issuer'),'D0MEMBER')->>'principal',false);
select atum.matrix_human_user_record(current_setting('d0.owner')::uuid,current_setting('d0.issuer'),'D0OWNER','@d0owner:company-host.invalid');
select atum.matrix_human_user_record(current_setting('d0.member')::uuid,current_setting('d0.issuer'),'D0MEMBER','@d0member:company-host.invalid');
select set_config('d0.company',atum.company_workspace_command_v11(current_setting('d0.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','D0 native company'))#>>'{company,id}',false);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
 values(current_setting('d0.company')::uuid,current_setting('d0.member')::uuid,'member','active',current_setting('d0.owner')::uuid,clock_timestamp(),1);
select set_config('d0.controller',gen_random_uuid()::text,false);
insert into atum_private.cloud_controllers(id) values(current_setting('d0.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest) values(current_setting('d0.controller')::uuid,repeat('c',64));
select atum.company_channel_manager_assign(current_setting('d0.controller')::uuid,repeat('c',64),current_setting('d0.issuer'),'D0MANAGER','@d0manager:company-host.invalid');
update atum_private.company_channel_manager set trust='active',session_state='active',session_id='D0MANAGERSESSION',session_expires=clock_timestamp()+interval '1 hour';
select set_config('d0.channel',(select id::text from atum_private.company_channels where company=current_setting('d0.company')::uuid and system_key='default'),false);
update atum_private.company_channels set state='active' where company=current_setting('d0.company')::uuid;

-- Bind the existing company identity (no controller lease/session/custody).
do $$ declare j atum_private.company_ai_identity_jobs;
begin
 select * into j from atum_private.company_ai_identity_jobs where company=current_setting('d0.company')::uuid;
 if not found then
   insert into atum.principals(kind) values('agent') returning id into j.agent;
   insert into atum_private.company_ai_identity_jobs(company,agent,username)
     values(current_setting('d0.company')::uuid,j.agent,'agent-'||substr(replace(gen_random_uuid()::text,'-',''),1,20)) returning * into j;
 end if;
 insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
  values(j.company,j.agent,current_setting('d0.issuer'),'D0COS','@d0cos:company-host.invalid');
 insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,kind)
  values(j.executor,j.company,j.device,gen_random_uuid(),'active',j.agent,'company_ai');
 insert into atum_private.company_ai_agents(company,agent,executor,state) values(j.company,j.agent,j.executor,'ready');
 insert into atum_private.cloud_enrollments(id,owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
  values(j.enrollment,j.company,j.agent,'company_ai',j.executor,current_setting('d0.controller')::uuid,gen_random_uuid(),repeat('d',64),1,'active','trusted');
 perform set_config('d0.agent',j.agent::text,false);
end $$;

-- Publish actual domain room/membership observations, not model attestations.
update atum_private.company_channel_rooms room set create_attempted=true,
 room='!d0-'||replace(room.channel::text,'-','')||':company-host.invalid',room_digest=repeat('a',64),policy_witness=repeat('b',64),
 reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
 reconciled_manager_epoch=(select assignment_epoch from atum_private.company_channel_manager where singleton),
 reconciled_channel_state='active',reconciled_members=atum_private.company_channel_expected_members(room.company,room.channel),
 reconciled_exclusions=atum_private.company_channel_expected_exclusions(room.company,room.channel)
 from atum_private.company_workspaces w,atum_private.company_channels ch
 where room.company=current_setting('d0.company')::uuid and w.principal=room.company and ch.company=room.company and ch.id=room.channel;
insert into atum_private.company_ai_channel_memberships(company,channel,agent,assignment_epoch,desired,reconciled_scope_digest,room,policy_witness)
 select ch.company,ch.id,current_setting('d0.agent')::uuid,1,true,repeat('e',64),room.room,repeat('b',64)
 from atum_private.company_channels ch join atum_private.company_channel_rooms room on room.company=ch.company and room.channel=ch.id
 where ch.company=current_setting('d0.company')::uuid
 on conflict(company,channel,agent) do update set desired=true,reconciled_scope_digest=excluded.reconciled_scope_digest,room=excluded.room,policy_witness=excluded.policy_witness;
insert into atum_private.company_ai_service_observations(company,channel,principal,kind,user_id,membership,join_event,manager_assignment_epoch,combined_scope_digest,room,policy_witness)
 select cm.company,cm.channel,cm.agent,'company_cos','@d0cos:company-host.invalid','join','$d0join',1,cm.reconciled_scope_digest,cm.room,cm.policy_witness
 from atum_private.company_ai_channel_memberships cm where cm.company=current_setting('d0.company')::uuid;

-- A real private-pair identity reservation/binding; its only human is d0.member.
select atum.company_private_cos_ensure(current_setting('d0.member')::uuid,current_setting('d0.company')::uuid,
 jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'action','ensure','trigger','dm_open'));
update atum_private.company_private_cos_identity_jobs set controller=current_setting('d0.controller')::uuid where company=current_setting('d0.company')::uuid;
do $$ declare j atum_private.company_private_cos_identity_jobs;
begin
 select * into j from atum_private.company_private_cos_identity_jobs where company=current_setting('d0.company')::uuid and member=current_setting('d0.member')::uuid;
 perform atum.company_private_cos_identity_provisioned(j.controller,repeat('c',64),j.executor,
  jsonb_build_object('schemaVersion',1,'membershipIncarnation',j.membership_incarnation,'issuer',current_setting('d0.issuer'),'masUser','D0PAIR','matrixUser','@d0pair:company-host.invalid'));
 perform atum.company_private_cos_identity_bound(j.controller,repeat('c',64),j.executor,
  jsonb_build_object('schemaVersion',1,'membershipIncarnation',j.membership_incarnation,'issuer',current_setting('d0.issuer'),'masUser','D0PAIR','matrixUser','@d0pair:company-host.invalid','roomId','!d0pair:company-host.invalid','profileDigest',repeat('f',64)));
 update atum_private.company_private_cos_pairs set state='ready' where membership_incarnation=j.membership_incarnation;
 update atum_private.cloud_enrollments set state='active',trust='trusted' where id=j.enrollment;
 perform set_config('d0.pair',j.agent::text,false);
end $$;

-- Exact-scope G12-style launch artifacts in the adopted private stores. These
-- fixture-only inserts stand for D1/G5's not-yet-activated company provisioner.
do $$ declare a uuid;computer uuid;incarnation uuid;token text;
begin
 foreach a in array array[current_setting('d0.agent')::uuid,current_setting('d0.pair')::uuid] loop
  computer:=gen_random_uuid();incarnation:=gen_random_uuid();token:=case when a=current_setting('d0.agent')::uuid then 'd0-company-runtime' else 'd0-pair-runtime' end;
  perform atum.agent_runtime_host_register(computer,incarnation,encode(sha256(convert_to('d0-host-secret','UTF8')),'hex'));
  insert into atum_private.agent_runtime(agent,owner,runtime,generation,state,desired,computer,incarnation)
   values(a,current_setting('d0.company')::uuid,'hermes',1,'active','running',computer,incarnation);
  insert into atum_private.agent_runtime_credentials(digest,agent,generation,computer,incarnation,audience,expires_at)
   values(encode(sha256(convert_to(token,'UTF8')),'hex'),a,1,computer,incarnation,'owner',clock_timestamp()+interval '10 minutes');
 end loop;
end $$;
select set_config('d0.binding',atum.company_host_binding('d0-company-runtime')::text,false);
select set_config('d0.pair_binding',atum.company_host_binding('d0-pair-runtime')::text,false);
