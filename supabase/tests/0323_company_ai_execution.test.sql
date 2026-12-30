begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_ai_runs'::regclass,'atum_private.company_ai_run_corrections'::regclass,
  'atum_private.company_ai_stop_requests'::regclass,'atum_private.company_ai_task_source_grants'::regclass,
  'atum_private.company_ai_outbox_commits'::regclass)),
  'all 0323 task, source and publication state is RLS-fenced');
select ok(not has_table_privilege('service_role','atum_private.company_ai_runs','SELECT')
  and not has_table_privilege('ledger_service','atum_private.company_ai_outbox_commits','SELECT'),
  'API and ledger roles have no ambient Company AI execution-table access');
-- Support both the isolated 0394 rollback harness and the current credentialed API.
select is((select count(*)::text from unnest(array[
  'atum.company_ai_intake(uuid,text,jsonb,jsonb)','atum.company_ai_stop(uuid,uuid,uuid,jsonb)',
  'atum.company_ai_agent(uuid,text,uuid,jsonb)','atum.company_ai_invocation(uuid,text,uuid,jsonb)',
  'atum.company_ai_context(uuid,text,uuid,jsonb)',case when to_regprocedure('atum.company_ai_publish_check(uuid,uuid,text,bigint,uuid,text)') is not null then 'atum.company_ai_publish_check(uuid,uuid,text,bigint,uuid,text)' else 'atum.company_ai_publish_check(uuid,uuid,text,bigint)' end,
  case when to_regprocedure('atum.company_funding_reserve_v2(uuid,bigint,integer,uuid,text)') is not null then 'atum.company_funding_reserve_v2(uuid,bigint,integer,uuid,text)' else 'atum.company_funding_reserve_v2(uuid,bigint,integer)' end,case when to_regprocedure('atum.company_funding_check_v2(uuid,uuid,text)') is not null then 'atum.company_funding_check_v2(uuid,uuid,text)' else 'atum.company_funding_check_v2(uuid)' end,
  case when to_regprocedure('atum.company_funding_settle_v2(uuid,jsonb,integer,text,uuid,text)') is not null then 'atum.company_funding_settle_v2(uuid,jsonb,integer,text,uuid,text)' else 'atum.company_funding_settle_v2(uuid,jsonb,integer,text)' end
]) f where has_function_privilege('service_role',f,'EXECUTE')),'9',
  'service role receives the nine narrow P4 entry points');
select ok(has_function_privilege('ledger_service','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.company_ai_scope_current(uuid)','EXECUTE'),
  'the gateway check is ledger-only and scope derivation stays private');

select set_config('c323.issuer','https://company-ai-0323.invalid/'||gen_random_uuid(),true);
select set_config('c323.owner_subject','owner'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('c323.owner',atum.matrix_resolve_principal(
  current_setting('c323.issuer'),current_setting('c323.owner_subject'))->>'principal',true);
select set_config('c323.tmp',atum.matrix_human_user_record(current_setting('c323.owner')::uuid,
  current_setting('c323.issuer'),current_setting('c323.owner_subject'),'@c323-owner:matrix.invalid')::text,true);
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
values(current_setting('c323.controller')::uuid,repeat('3',64));
select set_config('c323.work',atum.company_ai_assignment_work(
  current_setting('c323.controller')::uuid,repeat('3',64),null)::text,true);
select set_config('c323.agent',current_setting('c323.work')::jsonb#>>'{_identityWork,0,agentPrincipal}',true);
select set_config('c323.executor',current_setting('c323.work')::jsonb#>>'{_identityWork,0,executorId}',true);
select set_config('c323.bound',atum.company_ai_identity_bound(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.company')::uuid,current_setting('c323.agent')::uuid,current_setting('c323.executor')::uuid,
  current_setting('c323.issuer'),'C323COS','@c323-cos:matrix.invalid')::text,true);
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
  repeat('3',64),current_setting('c323.issuer'),'C323MANAGER','@c323-manager:matrix.invalid')::text,true);
update atum_private.company_channel_manager set session_state='active',session_id='C323MANAGERSESSION',
  session_expires=clock_timestamp()+interval '1 hour',trust='active' where singleton;
update atum_private.company_channel_rooms room set create_attempted=true,room='!c323:matrix.invalid',
  room_digest=repeat('a',64),policy_witness=repeat('b',64),reconciled_authority_generation=w.generation,
  reconciled_channel_generation=ch.generation,reconciled_manager_epoch=manager.assignment_epoch,
  reconciled_channel_state='active',reconciled_members=array[current_setting('c323.owner')::uuid],
  reconciled_exclusions='{}'
from atum_private.company_workspaces w,atum_private.company_channels ch,atum_private.company_channel_manager manager
where room.company=current_setting('c323.company')::uuid and room.channel=current_setting('c323.channel')::uuid
  and w.principal=room.company and ch.company=room.company and ch.id=room.channel and manager.singleton;
update atum_private.company_ai_channel_memberships set reconciled_scope_digest=repeat('c',64),
  room='!c323:matrix.invalid',policy_witness=repeat('d',64),desired=true
where company=current_setting('c323.company')::uuid and channel=current_setting('c323.channel')::uuid;
insert into atum_private.company_ai_service_observations(company,channel,principal,kind,user_id,membership,
  join_event,manager_assignment_epoch,combined_scope_digest,room,policy_witness)
values(current_setting('c323.company')::uuid,current_setting('c323.channel')::uuid,current_setting('c323.agent')::uuid,
  'company_cos','@c323-cos:matrix.invalid','join','$c323-cos',1,repeat('c',64),'!c323:matrix.invalid',repeat('d',64));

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
  'C323READER','@c323-reader:matrix.invalid');
insert into atum_private.company_project_reader_receipts(company,project,source,reader,kind,state,
  authority_generation,source_generation,assignment_epoch,room,through_event,policy_witness,observed_at,input)
values(current_setting('c323.company')::uuid,current_setting('c323.project')::uuid,current_setting('c323.source')::uuid,
  current_setting('c323.reader')::uuid,'channel','live',1,1,1,'!c323:matrix.invalid','$through-c323',repeat('e',64),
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

select set_config('c323.holder',gen_random_uuid()::text,true);
select set_config('c323.lease',atum.company_ai_controller(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.executor')::uuid,'lease',jsonb_build_object('schemaVersion',1,'operation','acquire',
    'assignmentEpoch',1,'homeEpoch',1,'holderId',current_setting('c323.holder')::uuid))::text,true);
select set_config('c323.lease_token',current_setting('c323.lease')::jsonb->>'leaseToken',true);
select set_config('c323.lease_generation',current_setting('c323.lease')::jsonb->>'leaseGeneration',true);

-- Empty-wallet intake reaches the canonical queue, but dispatch creates no hold
-- or model grant and remains permanently budget-exhausted for this task.
select set_config('c323.req0',gen_random_uuid()::text,true);
select set_config('c323.intake0',atum.company_ai_intake(current_setting('c323.controller')::uuid,repeat('3',64),
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('c323.req0')::uuid,
    'executorId',current_setting('c323.executor')::uuid,'roomId','!c323:matrix.invalid','eventId','$mention-zero'),
  jsonb_build_object('schemaVersion',1,'companyId',current_setting('c323.company'),'channelId',current_setting('c323.channel'),
    'roomId','!c323:matrix.invalid','eventId','$mention-zero','threadRootEventId','$mention-zero','inReplyToEventId',null,
    'senderPrincipal',current_setting('c323.owner'),'senderMemberRef',atum_private.company_member_ref(
      current_setting('c323.company')::uuid,current_setting('c323.owner')::uuid),'senderUserId','@c323-owner:matrix.invalid',
    'agentPrincipal',current_setting('c323.agent'),'agentUserId','@c323-cos:matrix.invalid','relation','top_level',
    'eventType','m.room.message','messageType','m.text','original',true,'mentionedAgent',true,
    'requesterMembershipEpoch',1,'channelAdmissionGeneration',1,'authorityGeneration',1,'channelGeneration',1,
    'observedStreamPosition',10,'factsStreamPosition',10))::text,true);
select is(current_setting('c323.intake0')::jsonb->>'state','queued','a verified mention enters the canonical queue before funding');
select is(atum.company_ai_intake(current_setting('c323.controller')::uuid,repeat('3',64),
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('c323.req0')::uuid,
    'executorId',current_setting('c323.executor')::uuid,'roomId','!c323:matrix.invalid','eventId','$mention-zero'),
  jsonb_build_object('schemaVersion',1,'companyId',current_setting('c323.company'),'channelId',current_setting('c323.channel'),
    'roomId','!c323:matrix.invalid','eventId','$mention-zero','threadRootEventId','$mention-zero','inReplyToEventId',null,
    'senderPrincipal',current_setting('c323.owner'),'senderMemberRef',atum_private.company_member_ref(
      current_setting('c323.company')::uuid,current_setting('c323.owner')::uuid),'senderUserId','@c323-owner:matrix.invalid',
    'agentPrincipal',current_setting('c323.agent'),'agentUserId','@c323-cos:matrix.invalid','relation','top_level',
    'eventType','m.room.message','messageType','m.text','original',true,'mentionedAgent',true,
    'requesterMembershipEpoch',1,'channelAdmissionGeneration',1,'authorityGeneration',1,'channelGeneration',1,
    'observedStreamPosition',10,'factsStreamPosition',10))->>'state','duplicate',
  'duplicate event delivery reuses the same canonical task');
select is((select count(*)::text from atum_private.cloud_agent_queue where agent_principal=current_setting('c323.agent')::uuid),'1',
  'duplicate delivery creates one queue row');
select set_config('c323.take0',atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','take',
    'leaseToken',current_setting('c323.lease_token')))::text,true);
select set_config('c323.task0',current_setting('c323.take0')::jsonb#>>'{item,taskId}',true);
select set_config('c323.seq0',current_setting('c323.take0')::jsonb#>>'{item,seq}',true);
select set_config('c323.claim0',atum.company_ai_invocation(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','claim',
    'taskId',current_setting('c323.task0')::uuid,'leaseToken',current_setting('c323.lease_token')))::text,true);
select is(atum.company_ai_invocation(current_setting('c323.controller')::uuid,repeat('3',64),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'operation','dispatch','taskId',current_setting('c323.task0')::uuid,
    'leaseToken',current_setting('c323.lease_token'),'invocationId',(current_setting('c323.claim0')::jsonb->>'invocationId')::uuid))->>'_error',
  'budget_exhausted','an empty company wallet asks for top-up and never starts paid work');
select is((select count(*)::text from atum_private.company_funding_reservations
  where task=current_setting('c323.task0')::uuid),'0','exhaustion creates no company hold');
select is((select count(*)::text from atum_private.cloud_model_grants
  where company_task=current_setting('c323.task0')::uuid),'0','exhaustion mints no model grant');
select set_config('c323.outbox0',gen_random_uuid()::text,true);
select is(atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'operation','abandon','seq',current_setting('c323.seq0')::bigint,
    'leaseToken',current_setting('c323.lease_token'),'leaseGeneration',current_setting('c323.lease_generation')::bigint,
    'taskId',current_setting('c323.task0')::uuid,'reason','unfunded','outbox',jsonb_build_object(
      'outboxId',current_setting('c323.outbox0')::uuid,'kind','status','bodySha256',repeat('2',64),
      'bodyKey','v1/'||current_setting('c323.company')||'/'||current_setting('c323.agent')||'/outbox/'||
        current_setting('c323.outbox0'))))->>'state','dropped',
  'unfunded work closes through a body-sealed status without a paid dispatch');

-- A fresh mention after owner funding proves reserve -> dispatch -> settle ->
-- publish and all lost-response kill points with one hold, charge and send id.
select set_config('c323.credit',atum.company_funding_credit(current_setting('c323.company')::uuid,20000000000,
  'c323-test-credit',gen_random_uuid())::text,true);
select set_config('c323.req1',gen_random_uuid()::text,true);
select set_config('c323.intake1',atum.company_ai_intake(current_setting('c323.controller')::uuid,repeat('3',64),
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('c323.req1')::uuid,
    'executorId',current_setting('c323.executor')::uuid,'roomId','!c323:matrix.invalid','eventId','$mention-funded'),
  jsonb_build_object('schemaVersion',1,'companyId',current_setting('c323.company'),'channelId',current_setting('c323.channel'),
    'roomId','!c323:matrix.invalid','eventId','$mention-funded','threadRootEventId','$root-funded','inReplyToEventId',null,
    'senderPrincipal',current_setting('c323.owner'),'senderMemberRef',atum_private.company_member_ref(
      current_setting('c323.company')::uuid,current_setting('c323.owner')::uuid),'senderUserId','@c323-owner:matrix.invalid',
    'agentPrincipal',current_setting('c323.agent'),'agentUserId','@c323-cos:matrix.invalid','relation','thread',
    'eventType','m.room.message','messageType','m.text','original',true,'mentionedAgent',true,
    'requesterMembershipEpoch',1,'channelAdmissionGeneration',1,'authorityGeneration',1,'channelGeneration',1,
    'observedStreamPosition',11,'factsStreamPosition',11))::text,true);
select set_config('c323.take1',atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','take',
    'leaseToken',current_setting('c323.lease_token')))::text,true);
select set_config('c323.task1',current_setting('c323.take1')::jsonb#>>'{item,taskId}',true);
select set_config('c323.seq1',current_setting('c323.take1')::jsonb#>>'{item,seq}',true);
select set_config('c323.claim1',atum.company_ai_invocation(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','claim',
    'taskId',current_setting('c323.task1')::uuid,'leaseToken',current_setting('c323.lease_token')))::text,true);
select set_config('c323.reserve1',atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,10317213000,120)::text,true);
select is(current_setting('c323.reserve1')::jsonb->>'state','reserved','reserve kill point durably creates the one company hold');
select is(atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,10317213000,120),
  current_setting('c323.reserve1')::jsonb,'lost reserve response replays the same reservation');
select throws_ok(format('select atum.company_funding_reserve_v2(%L,10317213001,120)',current_setting('c323.task1')),
  'PT409','matrix_request_conflict','same task with a different ceiling conflicts');
select set_config('c323.dispatch1',atum.company_ai_invocation(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','dispatch',
    'taskId',current_setting('c323.task1')::uuid,'leaseToken',current_setting('c323.lease_token'),
    'invocationId',(current_setting('c323.claim1')::jsonb->>'invocationId')::uuid))::text,true);
select is(current_setting('c323.dispatch1')::jsonb->>'state','dispatched','funded dispatch mints the frozen company grant');
select is(atum.company_ai_invocation(current_setting('c323.controller')::uuid,repeat('3',64),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'operation','dispatch','taskId',current_setting('c323.task1')::uuid,
    'leaseToken',current_setting('c323.lease_token'),'invocationId',(current_setting('c323.claim1')::jsonb->>'invocationId')::uuid))->>'state',
  'unknown','lost dispatch response never mints a second recoverable token');
select is((select count(*)::text from ledger.holds where id=(select hold from atum_private.company_funding_reservations
  where task=current_setting('c323.task1')::uuid)),'1','reserve and dispatch share one ledger hold');
select ok(not exists(select 1 from ledger.principal_accounts where principal=current_setting('c323.owner')::uuid),
  'company execution never opens or consults the requester personal wallet');
select is((select count(*)::text from atum_private.cloud_model_grants where company_task=current_setting('c323.task1')::uuid),'1',
  'dispatch replay keeps one model grant');
select set_config('c323.token_digest',encode(extensions.digest(convert_to(
  current_setting('c323.dispatch1')::jsonb#>>'{grant,token}','utf8'),'sha256'),'hex'),true);
select is(atum.cloud_model_grant_check(current_setting('c323.token_digest'),current_setting('c323.controller')::uuid,
  repeat('3',64))->>'grantProfile','atum.company-ai/1','gateway check returns only the company grant profile');
select set_config('c323.cloud_res',(select cloud_admission_reservation::text from atum_private.company_funding_reservations
  where task=current_setting('c323.task1')::uuid),true);
select is(atum.cloud_admission_model_reserve(current_setting('c323.cloud_res')::uuid,'task-funded-model-1','default',5000000000)->>'state',
  'reserved','the model call consumes the parent company reservation without a second hold');
select is(atum.cloud_admission_charge(current_setting('c323.cloud_res')::uuid,'task-funded-model-1',3000000000)->>'state',
  'charged','actual metered model usage is recorded before settlement');
select is(atum.company_ai_context(current_setting('c323.controller')::uuid,repeat('3',64),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'taskId',current_setting('c323.task1')::uuid,
    'leaseToken',current_setting('c323.lease_token')))#>>'{evidence,0,excerpt}','Channel A evidence only.',
  'context fetch returns only destination-channel cited evidence');
select is(atum.company_ai_context(current_setting('c323.controller')::uuid,repeat('3',64),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'taskId',current_setting('c323.task1')::uuid,
    'leaseToken',current_setting('c323.lease_token')))#>>'{scope,scopeDigest}',
  (select publication_scope_digest from atum_private.company_ai_runs where task=current_setting('c323.task1')::uuid),
  'context scope is the stable server-issued epoch digest');
update atum_private.company_project_reader_receipts set observed_at=clock_timestamp(),updated_at=clock_timestamp()
where company=current_setting('c323.company')::uuid and project=current_setting('c323.project')::uuid
  and source=current_setting('c323.source')::uuid;
select is(atum.company_ai_context(current_setting('c323.controller')::uuid,repeat('3',64),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'taskId',current_setting('c323.task1')::uuid,
    'leaseToken',current_setting('c323.lease_token')))#>>'{scope,scopeDigest}',
  (select publication_scope_digest from atum_private.company_ai_runs where task=current_setting('c323.task1')::uuid),
  'ordinary receipt polling does not churn the cached context epoch');

-- Mandatory sibling-channel leak at context fetch.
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
update atum_private.company_channel_rooms room set create_attempted=true,room='!c323-sibling:matrix.invalid',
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
select throws_ok(format($q$select atum.company_ai_context(%L,%L,%L,%L::jsonb)$q$,
  current_setting('c323.controller'),repeat('3',64),current_setting('c323.executor'),
  jsonb_build_object('schemaVersion',1,'taskId',current_setting('c323.task1')::uuid,
    'leaseToken',current_setting('c323.lease_token'))::text),
  'matrix_denied','sibling-channel evidence is refused before context leaves SQL');
rollback to sibling_context;

select is(atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'operation','dispatched','seq',current_setting('c323.seq1')::bigint,
    'leaseToken',current_setting('c323.lease_token'),'taskId',current_setting('c323.task1')::uuid,
    'invocationId',(current_setting('c323.claim1')::jsonb->>'invocationId')::uuid))->>'ok','true',
  'canonical queue binds the funded invocation once');
select set_config('c323.outbox1',gen_random_uuid()::text,true);
select set_config('c323.commit1',atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','commit',
    'seq',current_setting('c323.seq1')::bigint,'leaseToken',current_setting('c323.lease_token'),
    'leaseGeneration',current_setting('c323.lease_generation')::bigint,'taskId',current_setting('c323.task1')::uuid,
    'invocationId',(current_setting('c323.claim1')::jsonb->>'invocationId')::uuid,'outcome','answered',
    'usage',jsonb_build_object('computeSeconds',90),'expectedGeneration',0,'outbox',jsonb_build_object(
      'outboxId',current_setting('c323.outbox1')::uuid,'kind','answer','bodySha256',repeat('7',64),
      'bodyKey','v1/'||current_setting('c323.company')||'/'||current_setting('c323.agent')||'/outbox/'||current_setting('c323.outbox1'))))::text,true);
select is((select charged from atum_private.company_funding_reservations where task=current_setting('c323.task1')::uuid),
  3000000000::bigint+(select ledger._usage_price(90,r) from ledger.usage_rates r
    where r.revision='cloud_compute@20261102.1'),
  'settlement charges actual metered model plus compute usage, not the ceiling');
select is((select ceiling-charged from atum_private.company_funding_reservations where task=current_setting('c323.task1')::uuid),
  (select h.amount-h.charged from atum_private.company_funding_reservations f join ledger.holds h on h.id=f.hold
    where f.task=current_setting('c323.task1')::uuid),
  'settlement releases exactly combined ceiling minus combined charge');
select is((select l.payer_kind||':'||l.quantity||':'||l.funding||':'||l.charged_micro_protons
  from atum_private.company_funding_reservations f join ledger.usage_lines l
    on l.source_reference='cloud_turn:'||f.cloud_admission_reservation::text
  where f.task=current_setting('c323.task1')::uuid),
  'company:90:wallet:'||(select ledger._usage_price(90,r) from ledger.usage_rates r
    where r.revision='cloud_compute@20261102.1')::text,
  'the public company settlement records one company-wallet compute line');
select is((select f.charged from atum_private.company_funding_reservations f
  where f.task=current_setting('c323.task1')::uuid),
  (select c.settled_model_micro_protons+l.charged_micro_protons
    from atum_private.company_funding_reservations f
    join atum.cloud_admission_reservations c on c.id=f.cloud_admission_reservation
    join ledger.usage_lines l on l.source_reference='cloud_turn:'||c.id::text
    where f.task=current_setting('c323.task1')::uuid),
  'the one company ledger settlement equals model actual plus the compute line');
select is(atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'operation','commit','seq',current_setting('c323.seq1')::bigint,
    'leaseToken',current_setting('c323.lease_token'),'leaseGeneration',current_setting('c323.lease_generation')::bigint,
    'taskId',current_setting('c323.task1')::uuid,'invocationId',(current_setting('c323.claim1')::jsonb->>'invocationId')::uuid,
    'outcome','answered','usage',jsonb_build_object('computeSeconds',90),'expectedGeneration',0,
    'outbox',jsonb_build_object('outboxId',current_setting('c323.outbox1')::uuid,'kind','answer','bodySha256',repeat('7',64),
      'bodyKey','v1/'||current_setting('c323.company')||'/'||current_setting('c323.agent')||'/outbox/'||current_setting('c323.outbox1')))),
  current_setting('c323.commit1')::jsonb,'lost settle/commit response replays one transaction and outbox');
select is((select count(*)::text from ledger.operations where kind='settle_usage'
  and principal=current_setting('c323.company')::uuid),'1','commit replay creates no second company charge');

select set_config('c323.scope1',(select publication_scope_digest from atum_private.company_ai_runs
  where task=current_setting('c323.task1')::uuid),true);
savepoint scope_mismatch;
select is(atum.company_ai_publish_check(current_setting('c323.task1')::uuid,current_setting('c323.outbox1')::uuid,
  repeat('f',64),0)->>'reason','scope_mismatch','scopeDigest mismatch is body-free and no-retry');
rollback to scope_mismatch;
savepoint correction_mismatch;
select is(atum.company_ai_intake(current_setting('c323.controller')::uuid,repeat('3',64),
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'executorId',current_setting('c323.executor')::uuid,'roomId','!c323:matrix.invalid','eventId','$correction-funded'),
  jsonb_build_object('schemaVersion',1,'companyId',current_setting('c323.company'),'channelId',current_setting('c323.channel'),
    'roomId','!c323:matrix.invalid','eventId','$correction-funded','threadRootEventId','$root-funded',
    'inReplyToEventId','$mention-funded','senderPrincipal',current_setting('c323.owner'),
    'senderMemberRef',atum_private.company_member_ref(current_setting('c323.company')::uuid,current_setting('c323.owner')::uuid),
    'senderUserId','@c323-owner:matrix.invalid','agentPrincipal',current_setting('c323.agent'),
    'agentUserId','@c323-cos:matrix.invalid','relation','thread','eventType','m.room.message','messageType','m.text',
    'original',true,'mentionedAgent',true,'requesterMembershipEpoch',1,'channelAdmissionGeneration',1,
    'authorityGeneration',1,'channelGeneration',1,'observedStreamPosition',12,'factsStreamPosition',12))->>'taskId',
  current_setting('c323.task1'),'a fresh mentioned reply corrects the existing task instead of creating paid work');
select is(atum.company_ai_publish_check(current_setting('c323.task1')::uuid,current_setting('c323.outbox1')::uuid,
  current_setting('c323.scope1'),0)->>'reason','correction_changed','correction mismatch is body-free and no-retry');
rollback to correction_mismatch;
savepoint sibling_publish;
insert into atum_private.company_ai_task_source_grants(task,company,project,source,channel,source_epoch,
  revision_digest,publication_generation,expires_at)
values(current_setting('c323.task1')::uuid,current_setting('c323.company')::uuid,current_setting('c323.project_b')::uuid,
  current_setting('c323.source_b')::uuid,current_setting('c323.channel_b')::uuid,1,repeat('9',64),1,clock_timestamp()+interval '5 minutes');
select is(atum.company_ai_publish_check(current_setting('c323.task1')::uuid,current_setting('c323.outbox1')::uuid,
  current_setting('c323.scope1'),0)->>'reason','scope_mismatch',
  'sibling-channel evidence is refused again at publication with no wider-room retry');
rollback to sibling_publish;
select set_config('c323.publish1',atum.company_ai_publish_check(current_setting('c323.task1')::uuid,
  current_setting('c323.outbox1')::uuid,current_setting('c323.scope1'),0)::text,true);
select is(current_setting('c323.publish1')::jsonb->>'roomId','!c323:matrix.invalid',
  'publication derives the exact destination room server-side');
select is(atum.company_ai_publish_check(current_setting('c323.task1')::uuid,current_setting('c323.outbox1')::uuid,
  current_setting('c323.scope1'),0)->>'transactionId',current_setting('c323.publish1')::jsonb->>'transactionId',
  'send kill point reuses one deterministic Matrix transaction id');
select is(atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'operation','published','taskId',current_setting('c323.task1')::uuid,
    'outboxId',current_setting('c323.outbox1')::uuid,'publishedEvent','$answer-funded',
    'scopeDigest',current_setting('c323.scope1'),'correctionRevision',0))->>'ok','true','publication acknowledgement records once');
select is(atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'operation','published','taskId',current_setting('c323.task1')::uuid,
    'outboxId',current_setting('c323.outbox1')::uuid,'publishedEvent','$answer-funded',
    'scopeDigest',current_setting('c323.scope1'),'correctionRevision',0))->>'ok','true','lost send acknowledgement replays without a second publication');
select is((select count(*)::text from atum_private.cloud_agent_outbox where outbox_id=current_setting('c323.outbox1')::uuid
  and state='published'),'1','send recovery leaves one published outbox row');

-- Cross-process restart recovery: a new lease holder learns each stale row's
-- task, run state and hold, then either releases it with one refund or adopts
-- it and re-dispatches the same task. A dispatched row keeps uncertain close.
create function pg_temp.c323_intake(p_event text,p_request uuid) returns jsonb
language sql set search_path=public,extensions as $$
  select atum.company_ai_intake(current_setting('c323.controller')::uuid,repeat('3',64),
    jsonb_build_object('schemaVersion',1,'requestId',p_request,
      'executorId',current_setting('c323.executor')::uuid,'roomId','!c323:matrix.invalid','eventId',p_event),
    jsonb_build_object('schemaVersion',1,'companyId',current_setting('c323.company'),
      'channelId',current_setting('c323.channel'),'roomId','!c323:matrix.invalid','eventId',p_event,
      'threadRootEventId',p_event,'inReplyToEventId',null,'senderPrincipal',current_setting('c323.owner'),
      'senderMemberRef',atum_private.company_member_ref(current_setting('c323.company')::uuid,
        current_setting('c323.owner')::uuid),'senderUserId','@c323-owner:matrix.invalid',
      'agentPrincipal',current_setting('c323.agent'),'agentUserId','@c323-cos:matrix.invalid',
      'relation','top_level','eventType','m.room.message','messageType','m.text','original',true,
      'mentionedAgent',true,'requesterMembershipEpoch',1,'channelAdmissionGeneration',1,
      'authorityGeneration',1,'channelGeneration',1,'observedStreamPosition',20,'factsStreamPosition',20));
$$;
create function pg_temp.c323_take() returns jsonb
language sql set search_path=public,extensions as $$
  select atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),
    current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','take',
      'leaseToken',current_setting('c323.lease_token')));
$$;
create function pg_temp.c323_claim(p_task uuid) returns jsonb
language sql set search_path=public,extensions as $$
  select atum.company_ai_invocation(current_setting('c323.controller')::uuid,repeat('3',64),
    current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','claim',
      'taskId',p_task,'leaseToken',current_setting('c323.lease_token')));
$$;
create function pg_temp.c323_dispatch(p_task uuid,p_invocation uuid) returns jsonb
language sql set search_path=public,extensions as $$
  select atum.company_ai_invocation(current_setting('c323.controller')::uuid,repeat('3',64),
    current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','dispatch',
      'taskId',p_task,'leaseToken',current_setting('c323.lease_token'),'invocationId',p_invocation));
$$;
create function pg_temp.c323_complete(p_task uuid,p_invocation uuid,p_outcome text,p_seconds integer) returns jsonb
language plpgsql set search_path=public,extensions as $$
begin
  return atum.company_ai_invocation(current_setting('c323.controller')::uuid,repeat('3',64),
    current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','complete',
      'taskId',p_task,'invocationId',p_invocation,
      'outcome',p_outcome,'usage',jsonb_build_object('computeSeconds',p_seconds)));
exception when others then
  return jsonb_build_object('error',sqlerrm,'state',sqlstate);
end $$;
create function pg_temp.c323_buckets() returns jsonb language sql as $$
  select jsonb_build_object('promo',b->'promo','earned',b->'earned','paid',b->'paid','held',b->'held')
  from (select ledger._balances(current_setting('c323.company')::uuid) b) x
$$;
create function pg_temp.c323_recover(p_seq bigint,p_task uuid,p_action text) returns jsonb
language sql set search_path=public,extensions as $$
  select atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),
    current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','recover',
      'leaseToken',current_setting('c323.lease_token'),'seq',p_seq,'taskId',p_task,'action',p_action));
$$;
create function pg_temp.c323_rotate() returns void language plpgsql as $$
declare lease jsonb;
begin
  update atum_private.company_ai_leases set acquired_at=clock_timestamp()-interval '2 minutes',
    expires_at=clock_timestamp()-interval '1 second'
    where executor=current_setting('c323.executor')::uuid;
  lease:=atum.company_ai_controller(current_setting('c323.controller')::uuid,repeat('3',64),
    current_setting('c323.executor')::uuid,'lease',jsonb_build_object('schemaVersion',1,'operation','acquire',
      'assignmentEpoch',1,'homeEpoch',1,'holderId',gen_random_uuid()));
  perform set_config('c323.lease',lease::text,true);
  perform set_config('c323.lease_token',lease->>'leaseToken',true);
  perform set_config('c323.lease_generation',lease->>'leaseGeneration',true);
end $$;

-- P3: public Company AI failure outcomes are platform faults. Nonzero elapsed
-- time is audit evidence only; it must not become billable compute.
savepoint p3_failed_nonbillable;
select set_config('c323.p3_failed_before',pg_temp.c323_buckets()::text,true);
select set_config('c323.p3_failed_intake',pg_temp.c323_intake('$p3-failed',gen_random_uuid())::text,true);
select set_config('c323.p3_failed_take',pg_temp.c323_take()::text,true);
select set_config('c323.p3_failed_task',current_setting('c323.p3_failed_take')::jsonb#>>'{item,taskId}',true);
select set_config('c323.p3_failed_claim',pg_temp.c323_claim(current_setting('c323.p3_failed_task')::uuid)::text,true);
select set_config('c323.p3_failed_invocation',current_setting('c323.p3_failed_claim')::jsonb->>'invocationId',true);
select pg_temp.c323_dispatch(current_setting('c323.p3_failed_task')::uuid,
  current_setting('c323.p3_failed_invocation')::uuid);
select set_config('c323.p3_failed_result',pg_temp.c323_complete(current_setting('c323.p3_failed_task')::uuid,
  current_setting('c323.p3_failed_invocation')::uuid,'failed',10)::text,true);
select is(current_setting('c323.p3_failed_result')::jsonb->>'state','failed',
  'P3 failed public completion succeeds with nonzero reported seconds');
select is((select charged from atum_private.company_funding_reservations
  where task=current_setting('c323.p3_failed_task')::uuid),0::bigint,
  'P3 failed public completion charges no company wallet debit');
select is((select count(*) from ledger.usage_lines l join atum_private.company_funding_reservations f
  on l.source_reference='cloud_turn:'||f.cloud_admission_reservation::text
  where f.task=current_setting('c323.p3_failed_task')::uuid),0::bigint,
  'P3 failed public completion records no billable compute line');
select is(pg_temp.c323_buckets(),current_setting('c323.p3_failed_before')::jsonb,
  'P3 failed public completion restores every company wallet bucket');
rollback to p3_failed_nonbillable;

savepoint p3_uncertain_nonbillable;
select set_config('c323.p3_uncertain_before',pg_temp.c323_buckets()::text,true);
select set_config('c323.p3_uncertain_intake',pg_temp.c323_intake('$p3-uncertain',gen_random_uuid())::text,true);
select set_config('c323.p3_uncertain_take',pg_temp.c323_take()::text,true);
select set_config('c323.p3_uncertain_task',current_setting('c323.p3_uncertain_take')::jsonb#>>'{item,taskId}',true);
select set_config('c323.p3_uncertain_claim',pg_temp.c323_claim(current_setting('c323.p3_uncertain_task')::uuid)::text,true);
select set_config('c323.p3_uncertain_invocation',current_setting('c323.p3_uncertain_claim')::jsonb->>'invocationId',true);
select pg_temp.c323_dispatch(current_setting('c323.p3_uncertain_task')::uuid,
  current_setting('c323.p3_uncertain_invocation')::uuid);
select set_config('c323.p3_uncertain_result',pg_temp.c323_complete(current_setting('c323.p3_uncertain_task')::uuid,
  current_setting('c323.p3_uncertain_invocation')::uuid,'uncertain',10)::text,true);
select is(current_setting('c323.p3_uncertain_result')::jsonb->>'state','uncertain',
  'P3 uncertain public completion succeeds with nonzero reported seconds');
select is((select charged from atum_private.company_funding_reservations
  where task=current_setting('c323.p3_uncertain_task')::uuid),0::bigint,
  'P3 uncertain public completion charges no company wallet debit');
select is((select count(*) from ledger.usage_lines l join atum_private.company_funding_reservations f
  on l.source_reference='cloud_turn:'||f.cloud_admission_reservation::text
  where f.task=current_setting('c323.p3_uncertain_task')::uuid),0::bigint,
  'P3 uncertain public completion records no billable compute line');
select is(pg_temp.c323_buckets(),current_setting('c323.p3_uncertain_before')::jsonb,
  'P3 uncertain public completion restores every company wallet bucket');
rollback to p3_uncertain_nonbillable;

-- P3 expiry recovery: the conservative fence may charge first, but a later
-- public failed completion reverses the hold's exact closed_by operation once.
savepoint p3_company_expiry_credit;
select set_config('c323.p3_expiry_before',pg_temp.c323_buckets()::text,true);
select set_config('c323.p3_expiry_intake',pg_temp.c323_intake('$p3-expiry',gen_random_uuid())::text,true);
select set_config('c323.p3_expiry_take',pg_temp.c323_take()::text,true);
select set_config('c323.p3_expiry_task',current_setting('c323.p3_expiry_take')::jsonb#>>'{item,taskId}',true);
select set_config('c323.p3_expiry_claim',pg_temp.c323_claim(current_setting('c323.p3_expiry_task')::uuid)::text,true);
select set_config('c323.p3_expiry_invocation',current_setting('c323.p3_expiry_claim')::jsonb->>'invocationId',true);
select pg_temp.c323_dispatch(current_setting('c323.p3_expiry_task')::uuid,
  current_setting('c323.p3_expiry_invocation')::uuid);
select set_config('c323.p3_expiry_res',(select cloud_admission_reservation::text
  from atum_private.company_funding_reservations where task=current_setting('c323.p3_expiry_task')::uuid),true);
update atum.cloud_admission_reservations set expires_at=clock_timestamp()-interval '1 second'
  where id=current_setting('c323.p3_expiry_res')::uuid;
select ok(atum_private.cloud_admission_expire_one(current_setting('c323.p3_expiry_res')::uuid),
  'P3 company expiry fence closes the combined hold first');
create temporary table p3_expiry_complete on commit drop as select pg_temp.c323_complete(
  current_setting('c323.p3_expiry_task')::uuid,current_setting('c323.p3_expiry_invocation')::uuid,'failed',10) r;
select is((select r->>'state' from p3_expiry_complete),'failed',
  'P3 failed public completion recovers an already-expired company reservation');
select is(pg_temp.c323_buckets(),current_setting('c323.p3_expiry_before')::jsonb,
  'P3 company expiry credit restores every wallet bucket');
select is((select count(*) from ledger.operations where kind='reverse' and reference=(
  select closed_by::text from ledger.holds h join atum_private.company_funding_reservations f on f.hold=h.id
  where f.task=current_setting('c323.p3_expiry_task')::uuid)),1::bigint,
  'P3 company expiry credit reverses the hold closed_by operation exactly once');
select is((select result->>'creditedComputeSeconds' from ledger.operations
  where kind='cloud_admission_settle' and idempotency_key='cloud-credit:'||current_setting('c323.p3_expiry_res')),
  '120','P3 company expiry credit retains credited-second evidence');
select is(pg_temp.c323_complete(current_setting('c323.p3_expiry_task')::uuid,
  current_setting('c323.p3_expiry_invocation')::uuid,'failed',10),(select r from p3_expiry_complete),
  'P3 company expiry completion and credit replay without another debit');
select is((select count(*) from ledger.operations where kind='reverse' and reference=(
  select closed_by::text from ledger.holds h join atum_private.company_funding_reservations f on f.hold=h.id
  where f.task=current_setting('c323.p3_expiry_task')::uuid)),1::bigint,
  'P3 company expiry replay keeps one reversal');
rollback to p3_company_expiry_credit;

-- A crash after reserve but before dispatch leaves an unspent hold. Release
-- refunds it exactly once and terminally cancels the task.
select set_config('c323.crash_rel',pg_temp.c323_intake('$mention-crash-release',gen_random_uuid())::text,true);
select set_config('c323.crash_rel_take',pg_temp.c323_take()::text,true);
select is(jsonb_array_length(current_setting('c323.crash_rel_take')::jsonb->'staleItems'),0,
  'a healthy take reports an empty stale recovery list');
select set_config('c323.crash_rel_task',current_setting('c323.crash_rel_take')::jsonb#>>'{item,taskId}',true);
select set_config('c323.crash_rel_seq',current_setting('c323.crash_rel_take')::jsonb#>>'{item,seq}',true);
select set_config('c323.crash_rel_claim',pg_temp.c323_claim(current_setting('c323.crash_rel_task')::uuid)::text,true);
select is(atum.company_funding_reserve_v2(current_setting('c323.crash_rel_task')::uuid,10317213000,120)->>'state',
  'reserved','the crashed holder leaves one open pre-dispatch hold');
select pg_temp.c323_rotate();
select set_config('c323.crash_rel_stale',pg_temp.c323_take()::text,true);
select ok(jsonb_typeof(current_setting('c323.crash_rel_stale')::jsonb->'item')='null'
  and jsonb_array_length(current_setting('c323.crash_rel_stale')::jsonb->'stale')=1,
  'the new holder sees the stale row before taking anything new');
select is(current_setting('c323.crash_rel_stale')::jsonb#>>'{staleItems,0,taskId}',
  current_setting('c323.crash_rel_task'),'stale identity carries the task id');
select is(current_setting('c323.crash_rel_stale')::jsonb#>>'{staleItems,0,state}','claimed',
  'stale identity carries the claimed run state');
select is(current_setting('c323.crash_rel_stale')::jsonb#>>'{staleItems,0,hold}','true',
  'stale identity says the hold exists');
select is(current_setting('c323.crash_rel_stale')::jsonb#>>'{staleItems,0,dispatched}','false',
  'stale identity separates an undispatched queue row');
select set_config('c323.crash_rel_release',pg_temp.c323_recover(
  current_setting('c323.crash_rel_seq')::bigint,current_setting('c323.crash_rel_task')::uuid,'release')::text,true);
select is(current_setting('c323.crash_rel_release')::jsonb->>'action','release',
  'the new holder can release the undispatched stale row');
select is(current_setting('c323.crash_rel_release')::jsonb->>'state','cancelled',
  'release terminally cancels the crashed task');
select is(current_setting('c323.crash_rel_release')::jsonb->>'chargedMicroProtons','0',
  'release charges nothing');
select is((current_setting('c323.crash_rel_release')::jsonb->>'releasedMicroProtons')::bigint,
  (select ceiling from atum_private.company_funding_reservations
    where task=current_setting('c323.crash_rel_task')::uuid),
  'release returns the whole unspent combined hold');
select is((select state||'/'||charged::text from ledger.holds where id=(select hold from
  atum_private.company_funding_reservations where task=current_setting('c323.crash_rel_task')::uuid)),
  'settled/0','the refunded hold is closed at zero charge');
select is((select count(*)::text from ledger.operations where kind='settle_usage'
  and reference=(select hold::text from atum_private.company_funding_reservations
    where task=current_setting('c323.crash_rel_task')::uuid)),'1','the hold is refunded exactly once');
select is((select charged+(ceiling-charged) from atum_private.company_funding_reservations
  where task=current_setting('c323.crash_rel_task')::uuid),
  (select ceiling from atum_private.company_funding_reservations
    where task=current_setting('c323.crash_rel_task')::uuid),
  'release preserves charged plus released equals the combined ceiling');
select is(pg_temp.c323_recover(current_setting('c323.crash_rel_seq')::bigint,
  current_setting('c323.crash_rel_task')::uuid,'release'),current_setting('c323.crash_rel_release')::jsonb,
  'a lost release response replays without a second refund');
select is((select count(*)::text from ledger.operations where kind='settle_usage'
  and reference=(select hold::text from atum_private.company_funding_reservations
    where task=current_setting('c323.crash_rel_task')::uuid)),'1','release replay keeps one refund');

-- A crash after take/claim/reserve also recovers by adopting the same row and
-- re-dispatching the same task: one hold, one grant, one settlement.
select set_config('c323.crash_re',pg_temp.c323_intake('$mention-crash-redispatch',gen_random_uuid())::text,true);
select set_config('c323.crash_re_take',pg_temp.c323_take()::text,true);
select set_config('c323.crash_re_task',current_setting('c323.crash_re_take')::jsonb#>>'{item,taskId}',true);
select set_config('c323.crash_re_seq',current_setting('c323.crash_re_take')::jsonb#>>'{item,seq}',true);
select set_config('c323.crash_re_claim',pg_temp.c323_claim(current_setting('c323.crash_re_task')::uuid)::text,true);
select set_config('c323.crash_re_invocation',current_setting('c323.crash_re_claim')::jsonb->>'invocationId',true);
select is(atum.company_funding_reserve_v2(current_setting('c323.crash_re_task')::uuid,10317213000,120)->>'state',
  'reserved','the second crashed holder leaves one open pre-dispatch hold');
select pg_temp.c323_rotate();
select set_config('c323.crash_re_stale',pg_temp.c323_take()::text,true);
select is(current_setting('c323.crash_re_stale')::jsonb#>>'{staleItems,0,state}','claimed',
  'the new holder sees the claimed stale row');
select set_config('c323.crash_re_adopt',pg_temp.c323_recover(
  current_setting('c323.crash_re_seq')::bigint,current_setting('c323.crash_re_task')::uuid,'adopt')::text,true);
select is(current_setting('c323.crash_re_adopt')::jsonb->>'action','adopt',
  'adopt rebinds the stale row to the current lease');
select is(current_setting('c323.crash_re_adopt')::jsonb->>'hold','true',
  'adopt reports the existing hold instead of minting a second one');
select is(pg_temp.c323_claim(current_setting('c323.crash_re_task')::uuid)->>'invocationId',
  current_setting('c323.crash_re_invocation'),'claim replays the same invocation identity');
select set_config('c323.crash_re_dispatch',pg_temp.c323_dispatch(current_setting('c323.crash_re_task')::uuid,
  current_setting('c323.crash_re_invocation')::uuid)::text,true);
select is(current_setting('c323.crash_re_dispatch')::jsonb->>'state','dispatched',
  're-dispatch resumes the same task');
select is(current_setting('c323.crash_re_dispatch')::jsonb#>>'{budget,firstAdmission}','false',
  're-dispatch reuses the crashed holder''s reservation');
select is((select count(*)::text from atum_private.cloud_model_grants
  where company_task=current_setting('c323.crash_re_task')::uuid),'1','re-dispatch mints exactly one grant');
select is((select count(*)::text from atum_private.company_funding_reservations
  where task=current_setting('c323.crash_re_task')::uuid),'1','re-dispatch keeps exactly one hold');
select is(atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','dispatched',
    'seq',current_setting('c323.crash_re_seq')::bigint,'leaseToken',current_setting('c323.lease_token'),
    'taskId',current_setting('c323.crash_re_task')::uuid,'invocationId',
    current_setting('c323.crash_re_invocation')::uuid))->>'ok','true','the adopted row binds its invocation once');
select set_config('c323.crash_re_outbox',gen_random_uuid()::text,true);
select is(atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','abandon',
    'seq',current_setting('c323.crash_re_seq')::bigint,'leaseToken',current_setting('c323.lease_token'),
    'leaseGeneration',current_setting('c323.lease_generation')::bigint,
    'taskId',current_setting('c323.crash_re_task')::uuid,'reason','stale','outbox',jsonb_build_object(
      'outboxId',current_setting('c323.crash_re_outbox')::uuid,'kind','status','bodySha256',repeat('4',64),
      'bodyKey','v1/'||current_setting('c323.company')||'/'||current_setting('c323.agent')||'/outbox/'||
        current_setting('c323.crash_re_outbox'))))->>'state','done',
  'the recovered task closes through the existing uncertain settlement');
select is((select charged+(ceiling-charged) from atum_private.company_funding_reservations
  where task=current_setting('c323.crash_re_task')::uuid),
  (select ceiling from atum_private.company_funding_reservations
    where task=current_setting('c323.crash_re_task')::uuid),
  're-dispatch and close preserve charged plus released equals the combined ceiling');

-- A crash after dispatch but before agent.dispatched is recoverable too, but
-- the minted grant is never refunded: adopt then settle it as uncertain.
select set_config('c323.crash_dp',pg_temp.c323_intake('$mention-crash-dispatched',gen_random_uuid())::text,true);
select set_config('c323.crash_dp_take',pg_temp.c323_take()::text,true);
select set_config('c323.crash_dp_task',current_setting('c323.crash_dp_take')::jsonb#>>'{item,taskId}',true);
select set_config('c323.crash_dp_seq',current_setting('c323.crash_dp_take')::jsonb#>>'{item,seq}',true);
select set_config('c323.crash_dp_claim',pg_temp.c323_claim(current_setting('c323.crash_dp_task')::uuid)::text,true);
select set_config('c323.crash_dp_invocation',current_setting('c323.crash_dp_claim')::jsonb->>'invocationId',true);
select set_config('c323.crash_dp_before',pg_temp.c323_buckets()::text,true);
select is(pg_temp.c323_dispatch(current_setting('c323.crash_dp_task')::uuid,
  current_setting('c323.crash_dp_invocation')::uuid)->>'state','dispatched',
  'the third holder crashes after minting its grant and before binding the queue');
select pg_temp.c323_rotate();
select set_config('c323.crash_dp_stale',pg_temp.c323_take()::text,true);
select is(current_setting('c323.crash_dp_stale')::jsonb#>>'{staleItems,0,state}','dispatched',
  'the new holder sees a dispatched-but-unbound stale row');
select is(current_setting('c323.crash_dp_stale')::jsonb#>>'{staleItems,0,dispatched}','false',
  'the queue bind flag is distinct from the run dispatch state');
select is(current_setting('c323.crash_dp_stale')::jsonb#>>'{staleItems,0,hold}','true',
  'a dispatched stale row still reports its hold');
select throws_ok(format('select pg_temp.c323_recover(%s,%L,%L)',
  current_setting('c323.crash_dp_seq'),current_setting('c323.crash_dp_task'),'release'),
  'PT409','matrix_request_conflict','a dispatched row is never refunded through release');
select set_config('c323.crash_dp_adopt',pg_temp.c323_recover(
  current_setting('c323.crash_dp_seq')::bigint,current_setting('c323.crash_dp_task')::uuid,'adopt')::text,true);
select is(current_setting('c323.crash_dp_adopt')::jsonb->>'state','dispatched',
  'adopt preserves the dispatched run state');
select is(atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','dispatched',
    'seq',current_setting('c323.crash_dp_seq')::bigint,'leaseToken',current_setting('c323.lease_token'),
    'taskId',current_setting('c323.crash_dp_task')::uuid,'invocationId',
    current_setting('c323.crash_dp_invocation')::uuid))->>'ok','true','the new holder binds the crashed dispatch');
select set_config('c323.crash_dp_outbox',gen_random_uuid()::text,true);
select is(atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','abandon',
    'seq',current_setting('c323.crash_dp_seq')::bigint,'leaseToken',current_setting('c323.lease_token'),
    'leaseGeneration',current_setting('c323.lease_generation')::bigint,
    'taskId',current_setting('c323.crash_dp_task')::uuid,'reason','stale','outbox',jsonb_build_object(
      'outboxId',current_setting('c323.crash_dp_outbox')::uuid,'kind','status','bodySha256',repeat('5',64),
      'bodyKey','v1/'||current_setting('c323.company')||'/'||current_setting('c323.agent')||'/outbox/'||
        current_setting('c323.crash_dp_outbox'))))->>'state','done',
  'the dispatched stale row keeps the existing uncertain settlement');
select is((select state::text from atum_private.company_ai_runs
  where task=current_setting('c323.crash_dp_task')::uuid),'uncertain','uncertain settlement is durable');
select is((select charged from atum_private.company_funding_reservations
  where task=current_setting('c323.crash_dp_task')::uuid),0::bigint,
  'uncertain close of a never-called grant charges zero');
select is(pg_temp.c323_buckets(),current_setting('c323.crash_dp_before')::jsonb,
  'uncertain close restores the company wallet exactly');
select is((select count(*) from ledger.usage_lines l join atum_private.company_funding_reservations f
  on l.source_reference='cloud_turn:'||f.cloud_admission_reservation::text
  where f.task=current_setting('c323.crash_dp_task')::uuid),0::bigint,
  'uncertain close records no billable compute');
select is((select count(*)::text from atum_private.cloud_model_grants
  where company_task=current_setting('c323.crash_dp_task')::uuid),'1','uncertain close never mints a second grant');

-- Stop before claim is sticky and creates no financial work.
select set_config('c323.req_stop',gen_random_uuid()::text,true);
select set_config('c323.intake_stop',atum.company_ai_intake(current_setting('c323.controller')::uuid,repeat('3',64),
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('c323.req_stop')::uuid,
    'executorId',current_setting('c323.executor')::uuid,'roomId','!c323:matrix.invalid','eventId','$mention-stop'),
  jsonb_build_object('schemaVersion',1,'companyId',current_setting('c323.company'),'channelId',current_setting('c323.channel'),
    'roomId','!c323:matrix.invalid','eventId','$mention-stop','threadRootEventId','$mention-stop','inReplyToEventId',null,
    'senderPrincipal',current_setting('c323.owner'),'senderMemberRef',atum_private.company_member_ref(
      current_setting('c323.company')::uuid,current_setting('c323.owner')::uuid),'senderUserId','@c323-owner:matrix.invalid',
    'agentPrincipal',current_setting('c323.agent'),'agentUserId','@c323-cos:matrix.invalid','relation','top_level',
    'eventType','m.room.message','messageType','m.text','original',true,'mentionedAgent',true,
    'requesterMembershipEpoch',1,'channelAdmissionGeneration',1,'authorityGeneration',1,'channelGeneration',1,
    'observedStreamPosition',12,'factsStreamPosition',12))::text,true);
select is(atum.company_ai_stop(current_setting('c323.owner')::uuid,current_setting('c323.company')::uuid,
  (current_setting('c323.intake_stop')::jsonb->>'taskId')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid()))->>'state','cancelled',
  'requester Stop before claim is sticky');
select is((select count(*)::text from atum_private.company_funding_reservations
  where task=(current_setting('c323.intake_stop')::jsonb->>'taskId')::uuid),'0','stopped queued work never reserves money');

-- Revoke requester admission during funded work: grant/context/publication fail
-- immediately while the already-held usage can still settle once.
select set_config('c323.req_revoke',gen_random_uuid()::text,true);
select set_config('c323.intake_revoke',atum.company_ai_intake(current_setting('c323.controller')::uuid,repeat('3',64),
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('c323.req_revoke')::uuid,
    'executorId',current_setting('c323.executor')::uuid,'roomId','!c323:matrix.invalid','eventId','$mention-revoke'),
  jsonb_build_object('schemaVersion',1,'companyId',current_setting('c323.company'),'channelId',current_setting('c323.channel'),
    'roomId','!c323:matrix.invalid','eventId','$mention-revoke','threadRootEventId','$mention-revoke','inReplyToEventId',null,
    'senderPrincipal',current_setting('c323.owner'),'senderMemberRef',atum_private.company_member_ref(
      current_setting('c323.company')::uuid,current_setting('c323.owner')::uuid),'senderUserId','@c323-owner:matrix.invalid',
    'agentPrincipal',current_setting('c323.agent'),'agentUserId','@c323-cos:matrix.invalid','relation','top_level',
    'eventType','m.room.message','messageType','m.text','original',true,'mentionedAgent',true,
    'requesterMembershipEpoch',1,'channelAdmissionGeneration',1,'authorityGeneration',1,'channelGeneration',1,
    'observedStreamPosition',13,'factsStreamPosition',13))::text,true);
select set_config('c323.take_revoke',atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','take','leaseToken',current_setting('c323.lease_token')))::text,true);
select set_config('c323.task_revoke',current_setting('c323.take_revoke')::jsonb#>>'{item,taskId}',true);
select set_config('c323.claim_revoke',atum.company_ai_invocation(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','claim',
    'taskId',current_setting('c323.task_revoke')::uuid,'leaseToken',current_setting('c323.lease_token')))::text,true);
select set_config('c323.dispatch_revoke',atum.company_ai_invocation(current_setting('c323.controller')::uuid,repeat('3',64),
  current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','dispatch',
    'taskId',current_setting('c323.task_revoke')::uuid,'leaseToken',current_setting('c323.lease_token'),
    'invocationId',(current_setting('c323.claim_revoke')::jsonb->>'invocationId')::uuid))::text,true);
select set_config('c323.revoke_digest',encode(extensions.digest(convert_to(
  current_setting('c323.dispatch_revoke')::jsonb#>>'{grant,token}','utf8'),'sha256'),'hex'),true);
update atum_private.company_channel_admissions set state='left',revoke_reason=null
where company=current_setting('c323.company')::uuid and channel=current_setting('c323.channel')::uuid
  and member=current_setting('c323.owner')::uuid;
select is(atum.cloud_model_grant_check(current_setting('c323.revoke_digest'),current_setting('c323.controller')::uuid,
  repeat('3',64))->>'state','revoked','authority loss mid-turn prevents another paid model call');
select throws_ok(format($q$select atum.company_ai_context(%L,%L,%L,%L::jsonb)$q$,
  current_setting('c323.controller'),repeat('3',64),current_setting('c323.executor'),
  jsonb_build_object('schemaVersion',1,'taskId',current_setting('c323.task_revoke')::uuid,
    'leaseToken',current_setting('c323.lease_token'))::text),
  'PT409','matrix_source_stale','revoke during work clears scoped context immediately');
select is(atum.company_ai_invocation(current_setting('c323.controller')::uuid,repeat('3',64),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'operation','complete','taskId',current_setting('c323.task_revoke')::uuid,
    'invocationId',(current_setting('c323.claim_revoke')::jsonb->>'invocationId')::uuid,'outcome','stopped',
    'usage',jsonb_build_object('computeSeconds',1)))->>'state','stopped',
  'revoked in-flight work still settles its existing bounded hold exactly once');

select * from finish();
rollback;
