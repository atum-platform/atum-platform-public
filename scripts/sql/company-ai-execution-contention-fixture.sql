\set ON_ERROR_STOP on
select set_config('c323x.issuer','https://company-ai-0323-contention.invalid',false);
select set_config('c323x.owner',atum.matrix_resolve_principal(current_setting('c323x.issuer'),'OWNER323X')->>'principal',false);
select atum.matrix_human_user_record(current_setting('c323x.owner')::uuid,current_setting('c323x.issuer'),
  'OWNER323X','@owner:company-ai-0323-contention.invalid');
select set_config('c323x.company','32300000-0000-4000-8000-000000000001',false);
insert into atum.principals(id,kind) values(current_setting('c323x.company')::uuid,'organization');
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner)
values(current_setting('c323x.company')::uuid,current_setting('c323x.issuer'),'0323 contention',
  current_setting('c323x.owner')::uuid,current_setting('c323x.owner')::uuid);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
values(current_setting('c323x.company')::uuid,current_setting('c323x.owner')::uuid,'admin','active',
  current_setting('c323x.owner')::uuid,clock_timestamp(),1);
select set_config('c323x.controller','32300000-0000-4000-8000-000000000002',false);
insert into atum_private.cloud_controllers(id) values(current_setting('c323x.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
values(current_setting('c323x.controller')::uuid,repeat('3',64));
select set_config('c323x.work',atum.company_ai_assignment_work(
  current_setting('c323x.controller')::uuid,repeat('3',64),null)::text,false);
select set_config('c323x.agent',current_setting('c323x.work')::jsonb#>>'{_identityWork,0,agentPrincipal}',false);
select set_config('c323x.executor',current_setting('c323x.work')::jsonb#>>'{_identityWork,0,executorId}',false);
select atum.company_ai_identity_bound(current_setting('c323x.controller')::uuid,repeat('3',64),
  current_setting('c323x.company')::uuid,current_setting('c323x.agent')::uuid,current_setting('c323x.executor')::uuid,
  current_setting('c323x.issuer'),'C323XCOS','@cos:company-ai-0323-contention.invalid');
update atum.matrix_executors set state='active',session_id='C323XSESSION',expires_at=clock_timestamp()+interval '1 hour'
where id=current_setting('c323x.executor')::uuid;
update atum_private.cloud_enrollments set state='active',trust='trusted'
where executor=current_setting('c323x.executor')::uuid;
select set_config('c323x.channel','32300000-0000-4000-8000-000000000003',false);
insert into atum_private.company_channels(id,company,display_name,state,created_by)
values(current_setting('c323x.channel')::uuid,current_setting('c323x.company')::uuid,'Contention','active',
  current_setting('c323x.owner')::uuid);
insert into atum_private.company_channel_admission_counters(company,channel,member,generation)
values(current_setting('c323x.company')::uuid,current_setting('c323x.channel')::uuid,current_setting('c323x.owner')::uuid,1);
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
values(current_setting('c323x.company')::uuid,current_setting('c323x.channel')::uuid,current_setting('c323x.owner')::uuid,1,1,'active');
select atum.company_channel_manager_assign(current_setting('c323x.controller')::uuid,repeat('3',64),
  current_setting('c323x.issuer'),'C323XMANAGER','@manager:company-ai-0323-contention.invalid');
update atum_private.company_channel_manager set session_state='active',session_id='C323XMANAGERSESSION',
  session_expires=clock_timestamp()+interval '1 hour',trust='active' where singleton;
update atum_private.company_channel_rooms room set create_attempted=true,room='!room:company-ai-0323-contention.invalid',
  room_digest=repeat('a',64),policy_witness=repeat('b',64),reconciled_authority_generation=w.generation,
  reconciled_channel_generation=ch.generation,reconciled_manager_epoch=manager.assignment_epoch,
  reconciled_channel_state='active',reconciled_members=array[current_setting('c323x.owner')::uuid],
  reconciled_exclusions='{}'
from atum_private.company_workspaces w,atum_private.company_channels ch,atum_private.company_channel_manager manager
where room.company=current_setting('c323x.company')::uuid and room.channel=current_setting('c323x.channel')::uuid
  and w.principal=room.company and ch.company=room.company and ch.id=room.channel and manager.singleton;
update atum_private.company_ai_channel_memberships set reconciled_scope_digest=repeat('c',64),
  room='!room:company-ai-0323-contention.invalid',policy_witness=repeat('d',64),desired=true
where company=current_setting('c323x.company')::uuid and channel=current_setting('c323x.channel')::uuid;
insert into atum_private.company_ai_service_observations(company,channel,principal,kind,user_id,membership,
  join_event,manager_assignment_epoch,combined_scope_digest,room,policy_witness)
values(current_setting('c323x.company')::uuid,current_setting('c323x.channel')::uuid,current_setting('c323x.agent')::uuid,
  'company_cos','@cos:company-ai-0323-contention.invalid','join','$cos',1,repeat('c',64),
  '!room:company-ai-0323-contention.invalid',repeat('d',64));
insert into atum_private.cloud_dispatch_policy(singleton,model_ceiling_micro_protons,compute_seconds,aliases,active)
values(true,10317213000,120,'["default"]',true)
on conflict(singleton) do update set model_ceiling_micro_protons=excluded.model_ceiling_micro_protons,
  compute_seconds=excluded.compute_seconds,aliases=excluded.aliases,active=true;
update atum_private.company_funding_policy set enabled=true,task_limit=10317213000,compute_seconds=120,
  model_policy_digest=(select policy_digest from atum_private.matrix_model_policy where singleton)
where company=current_setting('c323x.company')::uuid;
select atum.company_funding_credit(current_setting('c323x.company')::uuid,30000000000,
  '0323-contention',gen_random_uuid());
select set_config('c323x.holder','32300000-0000-4000-8000-000000000004',false);
select set_config('c323x.lease',atum.company_ai_controller(current_setting('c323x.controller')::uuid,repeat('3',64),
  current_setting('c323x.executor')::uuid,'lease',jsonb_build_object('schemaVersion',1,'operation','acquire',
    'assignmentEpoch',1,'homeEpoch',1,'holderId',current_setting('c323x.holder')::uuid))::text,false);
select set_config('c323x.task',atum.company_ai_intake(current_setting('c323x.controller')::uuid,repeat('3',64),
  jsonb_build_object('schemaVersion',1,'requestId','32300000-0000-4000-8000-000000000005',
    'executorId',current_setting('c323x.executor')::uuid,'roomId','!room:company-ai-0323-contention.invalid','eventId','$contention'),
  jsonb_build_object('schemaVersion',1,'companyId',current_setting('c323x.company'),'channelId',current_setting('c323x.channel'),
    'roomId','!room:company-ai-0323-contention.invalid','eventId','$contention','threadRootEventId','$contention','inReplyToEventId',null,
    'senderPrincipal',current_setting('c323x.owner'),'senderMemberRef',atum_private.company_member_ref(
      current_setting('c323x.company')::uuid,current_setting('c323x.owner')::uuid),
    'senderUserId','@owner:company-ai-0323-contention.invalid','agentPrincipal',current_setting('c323x.agent'),
    'agentUserId','@cos:company-ai-0323-contention.invalid','relation','top_level','eventType','m.room.message',
    'messageType','m.text','original',true,'mentionedAgent',true,'requesterMembershipEpoch',1,
    'channelAdmissionGeneration',1,'authorityGeneration',1,'channelGeneration',1,
    'observedStreamPosition',1,'factsStreamPosition',1))->>'taskId',false);
select set_config('c323x.take',atum.company_ai_agent(current_setting('c323x.controller')::uuid,repeat('3',64),
  current_setting('c323x.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','take',
    'leaseToken',current_setting('c323x.lease')::jsonb->>'leaseToken'))::text,false);
select atum.company_ai_invocation(current_setting('c323x.controller')::uuid,repeat('3',64),
  current_setting('c323x.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','claim',
    'taskId',current_setting('c323x.task')::uuid,'leaseToken',current_setting('c323x.lease')::jsonb->>'leaseToken'));
