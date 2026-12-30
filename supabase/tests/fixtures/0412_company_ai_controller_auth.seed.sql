select set_config('c412.digest',encode(extensions.digest(gen_random_uuid()::text,'sha256'),'hex'),true);
select set_config('c412.domain',replace(gen_random_uuid()::text,'-','')||'.matrix.invalid',true);
-- Planless real execution fixture derived from 0323: funded, settled run and sealed outbox.
select (select count(*)::text from unnest(array[
  'atum.company_ai_intake(uuid,text,jsonb,jsonb)','atum.company_ai_stop(uuid,uuid,uuid,jsonb)',
  'atum.company_ai_agent(uuid,text,uuid,jsonb)','atum.company_ai_invocation(uuid,text,uuid,jsonb)',
  'atum.company_ai_context(uuid,text,uuid,jsonb)','atum.company_ai_publish_check(uuid,uuid,text,bigint,uuid,text)',
  'atum.company_funding_reserve_v2(uuid,bigint,integer,uuid,text)','atum.company_funding_check_v2(uuid,uuid,text)',
  'atum.company_funding_settle_v2(uuid,jsonb,integer,text,uuid,text)'
]) f where has_function_privilege('service_role',f,'EXECUTE'));
select set_config('c323.issuer','https://company-ai-0323.invalid/'||gen_random_uuid(),true);
select set_config('c323.owner_subject','owner'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('c323.owner',atum.matrix_resolve_principal(
  current_setting('c323.issuer'),current_setting('c323.owner_subject'))->>'principal',true);
select set_config('c323.tmp',atum.matrix_human_user_record(current_setting('c323.owner')::uuid,
  current_setting('c323.issuer'),current_setting('c323.owner_subject'),('@c323-owner:'||current_setting('c412.domain')))::text,true);
select set_config('c323.company',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('c323.company')::uuid,'organization');
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner)
values(current_setting('c323.company')::uuid,current_setting('c323.issuer'),'Company AI execution',
  current_setting('c323.owner')::uuid,current_setting('c323.owner')::uuid);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
values(current_setting('c323.company')::uuid,current_setting('c323.owner')::uuid,'admin','active',
  current_setting('c323.owner')::uuid,clock_timestamp(),1);
select set_config('c323.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('c323.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
values(current_setting('c323.controller')::uuid,current_setting('c412.digest'));
select set_config('c323.work',atum.company_ai_assignment_work(
  current_setting('c323.controller')::uuid,current_setting('c412.digest'),null)::text,true);
select set_config('c323.agent',current_setting('c323.work')::jsonb#>>'{_identityWork,0,agentPrincipal}',true);
select set_config('c323.executor',current_setting('c323.work')::jsonb#>>'{_identityWork,0,executorId}',true);
select set_config('c323.bound',atum.company_ai_identity_bound(current_setting('c323.controller')::uuid,current_setting('c412.digest'),
  current_setting('c323.company')::uuid,current_setting('c323.agent')::uuid,current_setting('c323.executor')::uuid,
  current_setting('c323.issuer'),'C323COS',('@c323-cos:'||current_setting('c412.domain')))::text,true);
update atum.matrix_executors set state='active',session_id='C323SESSION',expires_at=clock_timestamp()+interval '1 hour'
  where id=current_setting('c323.executor')::uuid;
update atum_private.cloud_enrollments set state='active',trust='trusted'
  where executor=current_setting('c323.executor')::uuid;
select set_config('c323.project',gen_random_uuid()::text,true);
insert into atum_private.company_projects(id,company,display_name,created_by)
values(current_setting('c323.project')::uuid,current_setting('c323.company')::uuid,'Execution project',current_setting('c323.owner')::uuid);
insert into atum_private.company_project_members(company,project,member)
values(current_setting('c323.company')::uuid,current_setting('c323.project')::uuid,current_setting('c323.owner')::uuid);
insert into atum_private.company_project_source_sets(company,project,generation)
values(current_setting('c323.company')::uuid,current_setting('c323.project')::uuid,1);
select set_config('c323.channel',gen_random_uuid()::text,true);
insert into atum_private.company_channels(id,company,display_name,state,project,created_by)
values(current_setting('c323.channel')::uuid,current_setting('c323.company')::uuid,'Execution','active',
  current_setting('c323.project')::uuid,current_setting('c323.owner')::uuid);
insert into atum_private.company_channel_admission_counters(company,channel,member,generation)
values(current_setting('c323.company')::uuid,current_setting('c323.channel')::uuid,current_setting('c323.owner')::uuid,1);
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
values(current_setting('c323.company')::uuid,current_setting('c323.channel')::uuid,current_setting('c323.owner')::uuid,1,1,'active');
select set_config('c323.manager',atum.company_channel_manager_assign(current_setting('c323.controller')::uuid,
  current_setting('c412.digest'),current_setting('c323.issuer'),'C323MANAGER',('@c323-manager:'||current_setting('c412.domain')))::text,true);
update atum_private.company_channel_manager set session_state='active',session_id='C323MANAGERSESSION',
  session_expires=clock_timestamp()+interval '1 hour',trust='active' where singleton;
update atum_private.company_channel_rooms room set create_attempted=true,room=('!c323:'||current_setting('c412.domain')),
  room_digest=repeat('a',64),policy_witness=repeat('b',64),reconciled_authority_generation=w.generation,
  reconciled_channel_generation=ch.generation,reconciled_manager_epoch=manager.assignment_epoch,
  reconciled_channel_state='active',reconciled_members=array[current_setting('c323.owner')::uuid],
  reconciled_exclusions='{}'
from atum_private.company_workspaces w,atum_private.company_channels ch,atum_private.company_channel_manager manager
where room.company=current_setting('c323.company')::uuid and room.channel=current_setting('c323.channel')::uuid
  and w.principal=room.company and ch.company=room.company and ch.id=room.channel and manager.singleton;
update atum_private.company_ai_channel_memberships set reconciled_scope_digest=repeat('c',64),
  room=('!c323:'||current_setting('c412.domain')),policy_witness=repeat('d',64),desired=true
where company=current_setting('c323.company')::uuid and channel=current_setting('c323.channel')::uuid;
insert into atum_private.company_ai_service_observations(company,channel,principal,kind,user_id,membership,
  join_event,manager_assignment_epoch,combined_scope_digest,room,policy_witness)
values(current_setting('c323.company')::uuid,current_setting('c323.channel')::uuid,current_setting('c323.agent')::uuid,
  'company_cos',('@c323-cos:'||current_setting('c412.domain')),'join','$c323-cos',1,repeat('c',64),('!c323:'||current_setting('c412.domain')),repeat('d',64));
select set_config('c323.source',gen_random_uuid()::text,true);
insert into atum_private.company_project_sources(id,company,project,kind,channel,state,enrolled_by,generation)
values(current_setting('c323.source')::uuid,current_setting('c323.company')::uuid,current_setting('c323.project')::uuid,
  'channel',current_setting('c323.channel')::uuid,'active',current_setting('c323.owner')::uuid,1);
select set_config('c323.reader_principal',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('c323.reader_principal')::uuid,'agent');
select set_config('c323.reader',gen_random_uuid()::text,true);
insert into atum_private.company_project_readers(company,project,executor,principal,controller,issuer,mas_user,matrix_user)
values(current_setting('c323.company')::uuid,current_setting('c323.project')::uuid,current_setting('c323.reader')::uuid,
  current_setting('c323.reader_principal')::uuid,current_setting('c323.controller')::uuid,current_setting('c323.issuer'),
  'C323READER',('@c323-reader:'||current_setting('c412.domain')));
insert into atum_private.company_project_reader_receipts(company,project,source,reader,kind,state,
  authority_generation,source_generation,assignment_epoch,room,through_event,policy_witness,observed_at,input)
values(current_setting('c323.company')::uuid,current_setting('c323.project')::uuid,current_setting('c323.source')::uuid,
  current_setting('c323.reader')::uuid,'channel','live',1,1,1,('!c323:'||current_setting('c412.domain')),'$through-c323',repeat('e',64),
  clock_timestamp(),jsonb_build_object('revision','one'));
insert into atum_private.company_project_brief_sets(company,project)
values(current_setting('c323.company')::uuid,current_setting('c323.project')::uuid);
insert into atum_private.company_project_brief_versions(company,project,version,base_version,kind,reader,
  authority_generation,source_generation,assignment_epoch,as_of,input)
values(current_setting('c323.company')::uuid,current_setting('c323.project')::uuid,1,1,'base',
  current_setting('c323.reader')::uuid,1,1,1,clock_timestamp(),'{}');
insert into atum_private.company_project_brief_items(company,project,base_version,item_id,position,section,
  excerpt,kind,source,channel,event_id,cited_at,citation)
values(current_setting('c323.company')::uuid,current_setting('c323.project')::uuid,1,repeat('1',64),1,'decision',
  'Channel A evidence only.','channel',current_setting('c323.source')::uuid,current_setting('c323.channel')::uuid,
  '$evidence-a',clock_timestamp(),jsonb_build_object('kind','channel','sourceId',current_setting('c323.source'),
    'channelId',current_setting('c323.channel'),'eventId','$evidence-a','at','2026-10-27T02:00:00Z'));
update atum_private.company_project_brief_sets set current_version=1,current_base_version=1
where company=current_setting('c323.company')::uuid and project=current_setting('c323.project')::uuid;
insert into atum_private.cloud_dispatch_policy(singleton,model_ceiling_micro_protons,compute_seconds,aliases,active)
values(true,10317213000,120,'["default"]',true)
on conflict(singleton) do update set model_ceiling_micro_protons=excluded.model_ceiling_micro_protons,
  compute_seconds=excluded.compute_seconds,aliases=excluded.aliases,active=true;
update atum_private.company_funding_policy set enabled=true,task_limit=10317213000,compute_seconds=120,
  model_policy_digest=(select policy_digest from atum_private.matrix_model_policy where singleton)
where company=current_setting('c323.company')::uuid;
-- Roster cases must exist before dispatch freezes the live authority digest.
\if :{?roster_checkpoint}
\ir 0419_company_ai_channel_roster.seed.sql
\endif
select set_config('c323.holder',gen_random_uuid()::text,true);
select set_config('c323.lease',atum.company_ai_controller(current_setting('c323.controller')::uuid,current_setting('c412.digest'),
  current_setting('c323.executor')::uuid,'lease',jsonb_build_object('schemaVersion',1,'operation','acquire',
    'assignmentEpoch',1,'homeEpoch',1,'holderId',current_setting('c323.holder')::uuid))::text,true);
select set_config('c323.lease_token',current_setting('c323.lease')::jsonb->>'leaseToken',true);
select set_config('c323.lease_generation',current_setting('c323.lease')::jsonb->>'leaseGeneration',true);
select set_config('c323.req0',gen_random_uuid()::text,true);
select set_config('c323.intake0',atum.company_ai_intake(current_setting('c323.controller')::uuid,current_setting('c412.digest'),
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('c323.req0')::uuid,
    'executorId',current_setting('c323.executor')::uuid,'roomId',('!c323:'||current_setting('c412.domain')),'eventId','$mention-zero'),
  jsonb_build_object('schemaVersion',1,'companyId',current_setting('c323.company'),'channelId',current_setting('c323.channel'),
    'roomId',('!c323:'||current_setting('c412.domain')),'eventId','$mention-zero','threadRootEventId','$mention-zero','inReplyToEventId',null,
    'senderPrincipal',current_setting('c323.owner'),'senderMemberRef',atum_private.company_member_ref(
      current_setting('c323.company')::uuid,current_setting('c323.owner')::uuid),'senderUserId',('@c323-owner:'||current_setting('c412.domain')),
    'agentPrincipal',current_setting('c323.agent'),'agentUserId',('@c323-cos:'||current_setting('c412.domain')),'relation','top_level',
    'eventType','m.room.message','messageType','m.text','original',true,'mentionedAgent',true,
    'requesterMembershipEpoch',1,'channelAdmissionGeneration',1,'authorityGeneration',1,'channelGeneration',1,
    'observedStreamPosition',10,'factsStreamPosition',10))::text,true);
select current_setting('c323.intake0')::jsonb->>'state';
select atum.company_ai_intake(current_setting('c323.controller')::uuid,current_setting('c412.digest'),
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('c323.req0')::uuid,
    'executorId',current_setting('c323.executor')::uuid,'roomId',('!c323:'||current_setting('c412.domain')),'eventId','$mention-zero'),
  jsonb_build_object('schemaVersion',1,'companyId',current_setting('c323.company'),'channelId',current_setting('c323.channel'),
    'roomId',('!c323:'||current_setting('c412.domain')),'eventId','$mention-zero','threadRootEventId','$mention-zero','inReplyToEventId',null,
    'senderPrincipal',current_setting('c323.owner'),'senderMemberRef',atum_private.company_member_ref(
      current_setting('c323.company')::uuid,current_setting('c323.owner')::uuid),'senderUserId',('@c323-owner:'||current_setting('c412.domain')),
    'agentPrincipal',current_setting('c323.agent'),'agentUserId',('@c323-cos:'||current_setting('c412.domain')),'relation','top_level',
    'eventType','m.room.message','messageType','m.text','original',true,'mentionedAgent',true,
    'requesterMembershipEpoch',1,'channelAdmissionGeneration',1,'authorityGeneration',1,'channelGeneration',1,
    'observedStreamPosition',10,'factsStreamPosition',10))->>'state';
select (select count(*)::text from atum_private.cloud_agent_queue where agent_principal=current_setting('c323.agent')::uuid);
select set_config('c323.take0',atum.company_ai_agent(current_setting('c323.controller')::uuid,current_setting('c412.digest'),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','take',
    'leaseToken',current_setting('c323.lease_token')))::text,true);
select set_config('c323.task0',current_setting('c323.take0')::jsonb#>>'{item,taskId}',true);
select set_config('c323.seq0',current_setting('c323.take0')::jsonb#>>'{item,seq}',true);
select set_config('c323.claim0',atum.company_ai_invocation(current_setting('c323.controller')::uuid,current_setting('c412.digest'),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','claim',
    'taskId',current_setting('c323.task0')::uuid,'leaseToken',current_setting('c323.lease_token')))::text,true);
select atum.company_ai_invocation(current_setting('c323.controller')::uuid,current_setting('c412.digest'),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'operation','dispatch','taskId',current_setting('c323.task0')::uuid,
    'leaseToken',current_setting('c323.lease_token'),'invocationId',(current_setting('c323.claim0')::jsonb->>'invocationId')::uuid))->>'_error';
select (select count(*)::text from atum_private.company_funding_reservations
  where task=current_setting('c323.task0')::uuid);
select (select count(*)::text from atum_private.cloud_model_grants
  where company_task=current_setting('c323.task0')::uuid);
select set_config('c323.outbox0',gen_random_uuid()::text,true);
select atum.company_ai_agent(current_setting('c323.controller')::uuid,current_setting('c412.digest'),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'operation','abandon','seq',current_setting('c323.seq0')::bigint,
    'leaseToken',current_setting('c323.lease_token'),'leaseGeneration',current_setting('c323.lease_generation')::bigint,
    'taskId',current_setting('c323.task0')::uuid,'reason','unfunded','outbox',jsonb_build_object(
      'outboxId',current_setting('c323.outbox0')::uuid,'kind','status','bodySha256',repeat('2',64),
      'bodyKey','v1/'||current_setting('c323.company')||'/'||current_setting('c323.agent')||'/outbox/'||
        current_setting('c323.outbox0'))))->>'state';
select set_config('c323.credit',atum.company_funding_credit(current_setting('c323.company')::uuid,20000000000,
  'c323-test-credit',gen_random_uuid())::text,true);
select set_config('c323.req1',gen_random_uuid()::text,true);
select set_config('c323.intake1',atum.company_ai_intake(current_setting('c323.controller')::uuid,current_setting('c412.digest'),
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('c323.req1')::uuid,
    'executorId',current_setting('c323.executor')::uuid,'roomId',('!c323:'||current_setting('c412.domain')),'eventId','$mention-funded'),
  jsonb_build_object('schemaVersion',1,'companyId',current_setting('c323.company'),'channelId',current_setting('c323.channel'),
    'roomId',('!c323:'||current_setting('c412.domain')),'eventId','$mention-funded','threadRootEventId','$root-funded','inReplyToEventId',null,
    'senderPrincipal',current_setting('c323.owner'),'senderMemberRef',atum_private.company_member_ref(
      current_setting('c323.company')::uuid,current_setting('c323.owner')::uuid),'senderUserId',('@c323-owner:'||current_setting('c412.domain')),
    'agentPrincipal',current_setting('c323.agent'),'agentUserId',('@c323-cos:'||current_setting('c412.domain')),'relation','thread',
    'eventType','m.room.message','messageType','m.text','original',true,'mentionedAgent',true,
    'requesterMembershipEpoch',1,'channelAdmissionGeneration',1,'authorityGeneration',1,'channelGeneration',1,
    'observedStreamPosition',11,'factsStreamPosition',11))::text,true);
select set_config('c323.take1',atum.company_ai_agent(current_setting('c323.controller')::uuid,current_setting('c412.digest'),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','take',
    'leaseToken',current_setting('c323.lease_token')))::text,true);
select set_config('c323.task1',current_setting('c323.take1')::jsonb#>>'{item,taskId}',true);
select set_config('c323.seq1',current_setting('c323.take1')::jsonb#>>'{item,seq}',true);
select set_config('c323.claim1',atum.company_ai_invocation(current_setting('c323.controller')::uuid,current_setting('c412.digest'),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','claim',
    'taskId',current_setting('c323.task1')::uuid,'leaseToken',current_setting('c323.lease_token')))::text,true);
select set_config('c323.reserve1',atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,10317213000,120)::text,true);
select current_setting('c323.reserve1')::jsonb->>'state';
select atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,10317213000,120);
select set_config('c323.dispatch1',atum.company_ai_invocation(current_setting('c323.controller')::uuid,current_setting('c412.digest'),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','dispatch',
    'taskId',current_setting('c323.task1')::uuid,'leaseToken',current_setting('c323.lease_token'),
    'invocationId',(current_setting('c323.claim1')::jsonb->>'invocationId')::uuid))::text,true);
select current_setting('c323.dispatch1')::jsonb->>'state';
select atum.company_ai_invocation(current_setting('c323.controller')::uuid,current_setting('c412.digest'),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'operation','dispatch','taskId',current_setting('c323.task1')::uuid,
    'leaseToken',current_setting('c323.lease_token'),'invocationId',(current_setting('c323.claim1')::jsonb->>'invocationId')::uuid))->>'state';
select (select count(*)::text from ledger.holds where id=(select hold from atum_private.company_funding_reservations
  where task=current_setting('c323.task1')::uuid));
select (select count(*)::text from atum_private.cloud_model_grants where company_task=current_setting('c323.task1')::uuid);
select set_config('c323.token_digest',encode(extensions.digest(convert_to(
  current_setting('c323.dispatch1')::jsonb#>>'{grant,token}','utf8'),'sha256'),'hex'),true);
select atum.cloud_model_grant_check(current_setting('c323.token_digest'),current_setting('c323.controller')::uuid,
  current_setting('c412.digest'))->>'grantProfile';
select set_config('c323.cloud_res',(select cloud_admission_reservation::text from atum_private.company_funding_reservations
  where task=current_setting('c323.task1')::uuid),true);
select atum.cloud_admission_model_reserve(current_setting('c323.cloud_res')::uuid,'task-funded-model-1','default',5000000000)->>'state';
select atum.cloud_admission_charge(current_setting('c323.cloud_res')::uuid,'task-funded-model-1',3000000000)->>'state';
-- Roster tests need this live dispatched checkpoint, before settlement.
\if :{?roster_checkpoint}
\else
select atum.company_ai_context(current_setting('c323.controller')::uuid,current_setting('c412.digest'),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'taskId',current_setting('c323.task1')::uuid,
    'leaseToken',current_setting('c323.lease_token')))#>>'{evidence,0,excerpt}';
select atum.company_ai_context(current_setting('c323.controller')::uuid,current_setting('c412.digest'),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'taskId',current_setting('c323.task1')::uuid,
    'leaseToken',current_setting('c323.lease_token')))#>>'{scope,scopeDigest}';
update atum_private.company_project_reader_receipts set observed_at=clock_timestamp(),updated_at=clock_timestamp()
where company=current_setting('c323.company')::uuid and project=current_setting('c323.project')::uuid
  and source=current_setting('c323.source')::uuid;
select atum.company_ai_context(current_setting('c323.controller')::uuid,current_setting('c412.digest'),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'taskId',current_setting('c323.task1')::uuid,
    'leaseToken',current_setting('c323.lease_token')))#>>'{scope,scopeDigest}';
select set_config('c323.project_b',gen_random_uuid()::text,true);
insert into atum_private.company_projects(id,company,display_name,created_by)
values(current_setting('c323.project_b')::uuid,current_setting('c323.company')::uuid,'Sibling project',current_setting('c323.owner')::uuid);
insert into atum_private.company_project_members(company,project,member)
values(current_setting('c323.company')::uuid,current_setting('c323.project_b')::uuid,current_setting('c323.owner')::uuid);
insert into atum_private.company_project_source_sets(company,project,generation)
values(current_setting('c323.company')::uuid,current_setting('c323.project_b')::uuid,1);
select set_config('c323.channel_b',gen_random_uuid()::text,true);
insert into atum_private.company_channels(id,company,display_name,state,project,created_by)
values(current_setting('c323.channel_b')::uuid,current_setting('c323.company')::uuid,'Sibling private','active',
  current_setting('c323.project_b')::uuid,current_setting('c323.owner')::uuid);
insert into atum_private.company_channel_admission_counters(company,channel,member,generation)
values(current_setting('c323.company')::uuid,current_setting('c323.channel_b')::uuid,current_setting('c323.owner')::uuid,1);
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
values(current_setting('c323.company')::uuid,current_setting('c323.channel_b')::uuid,current_setting('c323.owner')::uuid,1,1,'active');
update atum_private.company_channel_rooms room set create_attempted=true,room=('!c323-sibling:'||current_setting('c412.domain')),
  room_digest=repeat('e',64),policy_witness=repeat('f',64),reconciled_authority_generation=w.generation,
  reconciled_channel_generation=ch.generation,reconciled_manager_epoch=manager.assignment_epoch,
  reconciled_channel_state='active',reconciled_members=array[current_setting('c323.owner')::uuid],
  reconciled_exclusions='{}'
from atum_private.company_workspaces w,atum_private.company_channels ch,atum_private.company_channel_manager manager
where room.company=current_setting('c323.company')::uuid and room.channel=current_setting('c323.channel_b')::uuid
  and w.principal=room.company and ch.company=room.company and ch.id=room.channel and manager.singleton;
select set_config('c323.source_b',gen_random_uuid()::text,true);
insert into atum_private.company_project_sources(id,company,project,kind,channel,state,enrolled_by,generation)
values(current_setting('c323.source_b')::uuid,current_setting('c323.company')::uuid,current_setting('c323.project_b')::uuid,
  'channel',current_setting('c323.channel_b')::uuid,'active',current_setting('c323.owner')::uuid,1);
savepoint sibling_context;
insert into atum_private.company_ai_task_source_grants(task,company,project,source,channel,source_epoch,
  revision_digest,publication_generation,expires_at)
values(current_setting('c323.task1')::uuid,current_setting('c323.company')::uuid,current_setting('c323.project_b')::uuid,
  current_setting('c323.source_b')::uuid,current_setting('c323.channel_b')::uuid,1,repeat('9',64),1,clock_timestamp()+interval '5 minutes');
rollback to sibling_context;
select atum.company_ai_agent(current_setting('c323.controller')::uuid,current_setting('c412.digest'),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'operation','dispatched','seq',current_setting('c323.seq1')::bigint,
    'leaseToken',current_setting('c323.lease_token'),'taskId',current_setting('c323.task1')::uuid,
    'invocationId',(current_setting('c323.claim1')::jsonb->>'invocationId')::uuid))->>'ok';
select set_config('c323.outbox1',gen_random_uuid()::text,true);
select set_config('c323.commit1',atum.company_ai_agent(current_setting('c323.controller')::uuid,current_setting('c412.digest'),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','commit',
    'seq',current_setting('c323.seq1')::bigint,'leaseToken',current_setting('c323.lease_token'),
    'leaseGeneration',current_setting('c323.lease_generation')::bigint,'taskId',current_setting('c323.task1')::uuid,
    'invocationId',(current_setting('c323.claim1')::jsonb->>'invocationId')::uuid,'outcome','answered',
    'usage',jsonb_build_object('computeSeconds',90),'expectedGeneration',0,'outbox',jsonb_build_object(
      'outboxId',current_setting('c323.outbox1')::uuid,'kind','answer','bodySha256',repeat('7',64),
      'bodyKey','v1/'||current_setting('c323.company')||'/'||current_setting('c323.agent')||'/outbox/'||current_setting('c323.outbox1'))))::text,true);
select (select charged from atum_private.company_funding_reservations where task=current_setting('c323.task1')::uuid);
select (select ceiling-charged from atum_private.company_funding_reservations where task=current_setting('c323.task1')::uuid);
select (select l.payer_kind||':'||l.quantity||':'||l.funding||':'||l.charged_micro_protons
  from atum_private.company_funding_reservations f join ledger.usage_lines l
    on l.source_reference='cloud_turn:'||f.cloud_admission_reservation::text
  where f.task=current_setting('c323.task1')::uuid);
select (select f.charged from atum_private.company_funding_reservations f
  where f.task=current_setting('c323.task1')::uuid);
select atum.company_ai_agent(current_setting('c323.controller')::uuid,current_setting('c412.digest'),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'operation','commit','seq',current_setting('c323.seq1')::bigint,
    'leaseToken',current_setting('c323.lease_token'),'leaseGeneration',current_setting('c323.lease_generation')::bigint,
    'taskId',current_setting('c323.task1')::uuid,'invocationId',(current_setting('c323.claim1')::jsonb->>'invocationId')::uuid,
    'outcome','answered','usage',jsonb_build_object('computeSeconds',90),'expectedGeneration',0,
    'outbox',jsonb_build_object('outboxId',current_setting('c323.outbox1')::uuid,'kind','answer','bodySha256',repeat('7',64),
      'bodyKey','v1/'||current_setting('c323.company')||'/'||current_setting('c323.agent')||'/outbox/'||current_setting('c323.outbox1'))));
select (select count(*)::text from ledger.operations where kind='settle_usage'
  and principal=current_setting('c323.company')::uuid);
select set_config('c323.scope1',(select publication_scope_digest from atum_private.company_ai_runs
  where task=current_setting('c323.task1')::uuid),true);

\endif
