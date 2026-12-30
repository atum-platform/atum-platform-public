\ir 0467_company_host.seed.sql
-- The shared fixture inserts membership directly; normal member admission also reserves its opaque ref.
select atum_private.company_member_ref(current_setting('d0.company')::uuid,current_setting('d0.member')::uuid);
-- A real owner-admitted private channel, so denial cannot pass merely because
-- the source channel is absent. Owner access is independently proved below.
select set_config('s1.private_channel',gen_random_uuid()::text,false);
insert into atum_private.company_channels(id,company,display_name,visibility,state,created_by)
 values(current_setting('s1.private_channel')::uuid,current_setting('d0.company')::uuid,'S1 owner private','private','active',current_setting('d0.owner')::uuid);
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
 values(current_setting('d0.company')::uuid,current_setting('s1.private_channel')::uuid,current_setting('d0.owner')::uuid,1,1,'active')
 on conflict(company,channel,member) do update set state='active',revoke_reason=null;
select ok(atum_private.company_channel_audience(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,current_setting('s1.private_channel')::uuid),'owner actually has private channel access');
-- Real specialist enrollment, placement, capability and process bearer; never a mocked binding.
do $$ declare a uuid:=gen_random_uuid(); x uuid:=gen_random_uuid(); computer uuid:=gen_random_uuid(); incarnation uuid:=gen_random_uuid(); h uuid:=gen_random_uuid();
begin
 insert into atum.principals(id,kind) values(a,'agent');
 insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
 values(current_setting('d0.company')::uuid,a,current_setting('d0.issuer'),'SPECIALIST','@specialist:company-host.invalid');
 insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,kind)
 values(x,current_setting('d0.company')::uuid,gen_random_uuid(),gen_random_uuid(),'active',a,'company_agent');
 insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
 values(current_setting('d0.company')::uuid,a,'company_agent',x,current_setting('d0.controller')::uuid,gen_random_uuid(),repeat('e',64),1,'active','trusted');
 perform atum.agent_runtime_host_register(computer,incarnation,encode(sha256(convert_to('specialist-host','UTF8')),'hex'));
 insert into atum_private.agent_runtime(agent,owner,runtime,generation,state,desired,computer,incarnation,image)
 values(a,current_setting('d0.company')::uuid,'hermes',1,'active','running',computer,incarnation,'sha256:certified-specialist');
 insert into atum_private.company_agent_hires(id,request,username,company,agent,executor,offer_id,offer_version,definition_revision,purchase,entitlement,state,paid_through_at,authority_generation,revision,definition,skills,model)
 values(h,gen_random_uuid(),'agent-specialist',current_setting('d0.company')::uuid,a,x,'company/researcher','1','1',gen_random_uuid(),gen_random_uuid(),'ready',clock_timestamp()+interval '1 day',1,1,
 '{"schema_version":1,"soul":"Research only the admitted channel.","model_alias":"binh-minh","reasoning":null,"skills":[]}','{}','binh-minh');
 insert into atum_private.company_agent_admissions values(h,current_setting('d0.company')::uuid,current_setting('d0.channel')::uuid,1,true);
 insert into atum_private.agent_runtime_credentials values(encode(sha256(convert_to('specialist-runtime','UTF8')),'hex'),a,1,computer,incarnation,'owner',clock_timestamp()+interval '10 minutes');
 perform set_config('s1.agent',a::text,false);
end $$;

insert into atum_private.company_hire_policy(company,enabled) values(current_setting('d0.company')::uuid,true);
