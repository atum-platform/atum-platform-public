-- Adopted real admission fixture from 0442_company_agent_channel.test.sql:1-258; recovery assertions follow.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- Fund the live managed policy; historical fixtures must not cap newer full-power slices.
select set_config('test.model_ceiling',greatest(10317213000,(select max_turn_micro_protons from atum_private.matrix_model_catalog where alias='nguyet-thuc'))::text,true);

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
select set_config('c323.agent',(select item->>'agentPrincipal' from jsonb_array_elements(current_setting('c323.work')::jsonb->'_identityWork') item where item->>'companyId'=current_setting('c323.company')),true);
select set_config('c323.executor',(select item->>'executorId' from jsonb_array_elements(current_setting('c323.work')::jsonb->'_identityWork') item where item->>'companyId'=current_setting('c323.company')),true);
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
values(true,current_setting('test.model_ceiling')::bigint,120,'["default"]',true)
on conflict(singleton) do update set model_ceiling_micro_protons=excluded.model_ceiling_micro_protons,
  compute_seconds=excluded.compute_seconds,aliases=excluded.aliases,active=true;
update atum_private.company_funding_policy set enabled=true,task_limit=current_setting('test.model_ceiling')::bigint,compute_seconds=120,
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
select set_config('c323.credit',atum.company_funding_credit(current_setting('c323.company')::uuid,greatest(20000000000,current_setting('test.model_ceiling')::bigint*2),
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
select set_config('c323.reserve1',atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,current_setting('test.model_ceiling')::bigint,120)::text,true);
select is(current_setting('c323.reserve1')::jsonb->>'state','reserved','reserve kill point durably creates the one company hold');
select is(atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,current_setting('test.model_ceiling')::bigint,120),
  current_setting('c323.reserve1')::jsonb,'lost reserve response replays the same reservation');
select throws_ok(format('select atum.company_funding_reserve_v2(%L,%s,120)',current_setting('c323.task1'),current_setting('test.model_ceiling')::bigint+1),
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

set local role service_role;
select set_config('fp.channel',atum.company_agent_native_dispatch(current_setting('c323.controller')::uuid,repeat('3',64),
 current_setting('c323.executor')::uuid,current_setting('c323.task1')::uuid,gen_random_uuid())::text,true);
select is(current_setting('fp.channel')::jsonb->>'profile','atum.company-ai/2','channel native profile');
select is(current_setting('fp.channel')::jsonb#>>'{binding,audience,kind}','channel','channel partition');
select is(current_setting('fp.channel')::jsonb#>>'{grant,toolProfile}','peer','channel native grant permits peer tools');
select 'NATIVE_DISPATCH_JSON '||current_setting('fp.channel');
select 'NATIVE_GRANT_JSON '||(current_setting('fp.channel')::jsonb->'grant')::text;
reset role;

select atum.company_ai_agent(current_setting('c323.controller')::uuid,repeat('3',64),current_setting('c323.executor')::uuid,
 jsonb_build_object('schemaVersion',1,'operation','dispatched','seq',current_setting('c323.seq1')::bigint,
 'leaseToken',current_setting('c323.lease_token'),'taskId',current_setting('c323.task1'),
 'invocationId',current_setting('c323.claim1')::jsonb->>'invocationId'));
reset role;
select to_regprocedure('atum_private.cloud_admission_model_reserve_pre_0447(uuid,text,text,bigint)') is not null as budget_0447 \gset
\if :budget_0447
-- Subtransaction keeps recovery fixtures intact while exercising real company funding.
create function pg_temp.elastic_company_probe() returns jsonb language plpgsql as $$
declare r uuid; base bigint:=current_setting('test.model_ceiling')::bigint; a jsonb; b jsonb; closed jsonb; replay jsonb; before_available bigint; after_available bigint;
begin
 begin
  select cloud_admission_reservation into r from atum_private.company_funding_reservations where task=current_setting('c323.task1')::uuid;
  select (ledger._balances(current_setting('c323.company')::uuid)->>'available')::bigint into before_available;
  a:=atum.cloud_admission_model_reserve(r,'elastic-a','default',base);
  b:=atum.cloud_admission_model_reserve(r,'elastic-b','default',base);
  -- 0447 waits for this reservation's in-flight call when growth exceeds consent.
  -- The company limit still binds: the sibling is denied without holding more money.
  if b->>'state' is distinct from 'denied'
    or b#>>'{admission,classification}' is distinct from 'capacity_pending'
    or b#>>'{admission,retryable}' is distinct from 'true'
    or exists(select 1 from atum_private.model_budget_growth_0447 where reservation=r)
    or (select ceiling_micro_protons from atum.cloud_admission_reservations where id=r) is distinct from base
    or (select sum(ceiling_micro_protons) from atum.cloud_admission_model_calls where reservation=r) is distinct from base
    or (ledger._balances(current_setting('c323.company')::uuid)->>'available')::bigint is distinct from before_available
  then raise exception 'explicit company task limit did not bind: %',b; end if;
  -- Synthetic consent allows the extra hold, without revising runtime authority.
  update atum_private.company_funding_policy set task_limit=base*11,company_daily_limit_micro_protons=null,requester_daily_limit_micro_protons=null where company=current_setting('c323.company')::uuid;
  perform atum.company_funding_credit(current_setting('c323.company')::uuid,base*2,'elastic-test',gen_random_uuid());
  b:=atum.cloud_admission_model_reserve(r,'elastic-b','default',base);
  if b->>'state'<>'reserved' then raise exception 'company growth failed %',b; end if;
  b:=atum.cloud_admission_model_reserve(r,'elastic-c','default',base);
  if b->>'state'<>'reserved' then raise exception 'company top-up failed %',b; end if;
  if atum_private.cloud_admission_releasable(current_setting('c323.company')::uuid,'company_wallet',null)
    <3*base then raise exception 'company releasability omitted growth'; end if;
  replay:=atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,base,120);
  perform atum.cloud_admission_charge(r,'elastic-a',10);
  perform atum.cloud_admission_charge(r,'elastic-b',10);
  perform atum.cloud_admission_charge(r,'elastic-c',10);
  closed:=atum.company_funding_settle_v2((select id from atum_private.company_funding_reservations where cloud_admission_reservation=r),'[{"requestKey":"elastic-a","alias":"default","state":"known","chargedMicroProtons":10},{"requestKey":"elastic-b","alias":"default","state":"known","chargedMicroProtons":10},{"requestKey":"elastic-c","alias":"default","state":"known","chargedMicroProtons":10}]',0,'elastic-close');
  select (ledger._balances(current_setting('c323.company')::uuid)->>'available')::bigint into after_available;
  raise sqlstate 'Z0447' using message=jsonb_build_object('a',a->>'state','b',b->>'state','charged',closed->'chargedMicroProtons',
   'released',closed->'releasedMicroProtons','replay',replay->>'state','netReleased',after_available-before_available)::text;
 exception when sqlstate 'Z0447' then return sqlerrm::jsonb;
 end;
end $$;
select set_config('elastic.company',pg_temp.elastic_company_probe()::text,true);
select is(current_setting('elastic.company')::jsonb->>'a','reserved','company native initial call admitted');
select is(current_setting('elastic.company')::jsonb->>'b','reserved','company extra call uses company wallet when consent covers growth');
select is(current_setting('elastic.company')::jsonb->>'replay','reserved','company reserve replay keeps original admission arguments after growth');
select is((current_setting('elastic.company')::jsonb->>'charged')::bigint,30::bigint,'company growth settles actual model charges');
select ok((current_setting('elastic.company')::jsonb->>'released')::bigint>=3*current_setting('test.model_ceiling')::bigint-30,'company settlement releases unused growth');
savepoint revoked_budget;
update atum_private.company_funding_policy set enabled=false where company=current_setting('c323.company')::uuid;
select is(atum.cloud_admission_model_reserve((select cloud_admission_reservation from atum_private.company_funding_reservations where task=current_setting('c323.task1')::uuid),'revoked-0447','default',1)->'admission'->>'classification','authority_revoked','0447 queued company request respects revocation');
select is((atum.cloud_admission_model_reserve((select cloud_admission_reservation from atum_private.company_funding_reservations where task=current_setting('c323.task1')::uuid),'revoked-0447','default',1)->'admission'->>'retryable')::boolean,false,'0447 never waits past authority revocation');
rollback to revoked_budget;
\endif
select set_config('rq.native',current_setting('fp.channel'),true);
create function pg_temp.rq_body(op text,eff text,opid uuid default null) returns jsonb language sql as $$
 select jsonb_build_object('schemaVersion',1,'operation',op,'requestId',gen_random_uuid(),
 'taskId',current_setting('rq.native')::jsonb->'taskId','invocationId',current_setting('rq.native')::jsonb->'invocationId',
 'homeId',current_setting('rq.native')::jsonb#>'{lease,homeId}',
 'leaseToken',current_setting('rq.native')::jsonb#>'{lease,leaseToken}',
 'leaseGeneration',current_setting('rq.native')::jsonb#>'{lease,leaseGeneration}',
 'disclosureEpoch',current_setting('rq.native')::jsonb#>'{binding,home,disclosureEpoch}',
 'expectedGeneration',current_setting('rq.native')::jsonb#>'{binding,home,generation}',
 'effect',eff,'tools','[]'::jsonb,'operationId',opid)
$$;
create function pg_temp.rq(body jsonb) returns jsonb language sql as $$
 select atum.company_agent_native_recovery(current_setting('c323.controller')::uuid,repeat('3',64),
 current_setting('c323.executor')::uuid,body)
$$;
select ok(not has_function_privilege('authenticated','atum.company_agent_native_recovery(uuid,text,uuid,jsonb)','execute')
 and not has_function_privilege('anon','atum.company_agent_native_recovery(uuid,text,uuid,jsonb)','execute'),
 'member and outsider have no recovery RPC authority');
select throws_ok(format('select pg_temp.rq(%L)',pg_temp.rq_body('close','none')||jsonb_build_object('homeId',gen_random_uuid())),
 '42501','company_agent_home_fenced','wrong home refused');
select throws_ok(format('select pg_temp.rq(%L)',pg_temp.rq_body('close','none')||jsonb_build_object('disclosureEpoch',99)),
 '42501','company_agent_home_fenced','wrong disclosure epoch refused');
select throws_ok(format('select pg_temp.rq(%L)',pg_temp.rq_body('close','none')||jsonb_build_object('leaseGeneration',99)),
 '42501','company_agent_home_fenced','wrong writer epoch refused');
select throws_ok(format('select pg_temp.rq(%L)',pg_temp.rq_body('requeue','none')),
 'PT409','company_agent_native_conflict','requeue requires spent grant closure');
select is(pg_temp.rq(pg_temp.rq_body('effects','none'))->>'state','recorded','effects before prompt do not close authority');
select throws_ok(format('select pg_temp.rq(%L)',pg_temp.rq_body('close','none')||jsonb_build_object('expectedGeneration',99)),
 '42501','company_agent_home_fenced','wrong pointer generation refused');
select throws_ok(format('select atum.company_agent_native_recovery(%L,%L,%L,%L)',
 current_setting('c323.controller'),repeat('0',64),current_setting('c323.executor'),pg_temp.rq_body('close','none')),
 '42501','matrix_denied','outsider controller credential denied');
select throws_ok(format('select atum.company_agent_native_recovery(%L,%L,%L,%L)',
 current_setting('c323.controller'),repeat('3',64),gen_random_uuid(),pg_temp.rq_body('close','none')),
 '42501','matrix_denied','other company executor cannot select this native task');
create temp table rq_ledger_before as select count(*) n from ledger.operations;
savepoint unbilled_case;
select atum.cloud_admission_model_reserve((current_setting('rq.native')::jsonb#>>'{grant,slice,cloudAdmissionReservationId}')::uuid,'pending-accounting','default',1);
select pg_temp.rq(pg_temp.rq_body('close','none'));
select throws_ok(format('select pg_temp.rq(%L)',pg_temp.rq_body('requeue','none')),
 'PT409','company_agent_native_conflict','unbilled model call blocks recovery after grant close');
rollback to unbilled_case;
savepoint none_case;
select is(pg_temp.rq(pg_temp.rq_body('close','none'))->>'state','closed','none closes spent model grant');
select set_config('rq.request',pg_temp.rq_body('requeue','none')::text,true);
select set_config('rq.result',pg_temp.rq(current_setting('rq.request')::jsonb)::text,true);
select is(current_setting('rq.result')::jsonb->>'state','dispatched','none gets fresh accounted dispatch');
select is(pg_temp.rq(current_setting('rq.request')::jsonb)::text,current_setting('rq.result'),'duplicate requeue identical');
create temp table rq_ledger_after as select count(*) n from ledger.operations;
select pg_temp.rq(current_setting('rq.request')::jsonb);
select is((select count(*) from ledger.operations),(select n from rq_ledger_after),'duplicate has zero ledger diff');
select is((select n from rq_ledger_after)-(select n from rq_ledger_before),2::bigint,'one settlement and one fresh hold operation');
select throws_ok(format('select pg_temp.rq(%L)',current_setting('rq.request')::jsonb||jsonb_build_object('effect','read_only')),
 'PT409','company_agent_native_conflict','duplicate id cannot alter evidence');
select throws_ok(format('select pg_temp.rq(%L)',pg_temp.rq_body('close','none')),
 '42501','company_agent_home_fenced','old attempt writer cannot close next grant');
select is((select count(*) from atum_private.company_funding_reservations where task=(current_setting('rq.native')::jsonb->>'taskId')::uuid),2::bigint,'two accounted attempts');
select is((select count(*) from ledger.holds h join atum_private.company_funding_reservations f on f.hold=h.id
 where f.task=(current_setting('rq.native')::jsonb->>'taskId')::uuid and h.state<>'open'),1::bigint,'old funding settled exactly once');
select isnt(current_setting('rq.result')::jsonb#>>'{dispatch,modelToken}',current_setting('rq.native')::jsonb->>'modelToken','fresh random model token');
select is(current_setting('rq.result')::jsonb#>>'{dispatch,grant,state}','active','next dispatch carries live grant');
select throws_ok($stale$select atum_private.company_ai_complete_0323(current_setting('c323.controller')::uuid,current_setting('c323.executor')::uuid,(current_setting('rq.native')::jsonb->>'taskId')::uuid,(current_setting('rq.native')::jsonb->>'invocationId')::uuid,'uncertain',0)$stale$,'42501','company_agent_home_fenced','stale completion cannot settle fresh funding');
select throws_ok($stale$select atum_private.company_ai_complete_0323(current_setting('c323.controller')::uuid,current_setting('c323.executor')::uuid,(current_setting('rq.native')::jsonb->>'taskId')::uuid,(current_setting('rq.native')::jsonb->>'invocationId')::uuid,'answered',12)$stale$,'42501','company_agent_home_fenced','stale completion cannot settle fresh funding');
select throws_ok($stale$select atum_private.company_ai_complete_0323(current_setting('c323.controller')::uuid,current_setting('c323.executor')::uuid,(current_setting('rq.native')::jsonb->>'taskId')::uuid,(current_setting('rq.native')::jsonb->>'invocationId')::uuid,'uncertain',0,'0'::jsonb)$stale$,'42501','company_agent_home_fenced','stale completion cannot settle fresh funding');
select is((select state from atum_private.company_ai_runs where task=(current_setting('rq.native')::jsonb->>'taskId')::uuid),'dispatched','stale completions leave new run dispatched');
select is((select count(*) from ledger.operations),(select n from rq_ledger_after),'stale completions have zero ledger diff');
savepoint current_receipt;
select lives_ok($current$select atum.company_ai_invocation(current_setting('c323.controller')::uuid,repeat('3',64),current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,'operation','complete','taskId',current_setting('rq.native')::jsonb->'taskId','invocationId',current_setting('rq.native')::jsonb->'invocationId','outcome','uncertain','usage',jsonb_build_object('computeSeconds',0),'nativeAttempt',1))$current$,'current native attempt completes through public receipt route');
rollback to current_receipt;
select lives_ok($success$select atum_private.company_ai_complete_0323(current_setting('c323.controller')::uuid,current_setting('c323.executor')::uuid,(current_setting('rq.native')::jsonb->>'taskId')::uuid,(current_setting('rq.native')::jsonb->>'invocationId')::uuid,'answered',0,'1'::jsonb)$success$,'readmitted attempt completes through existing settlement');
rollback to none_case;
savepoint read_case;
select pg_temp.rq(pg_temp.rq_body('close','read_only'));
select set_config('rq.read',pg_temp.rq(pg_temp.rq_body('requeue','read_only'))::text,true);
select is(current_setting('rq.read')::jsonb->>'state','dispatched','read-only gets fresh accounted dispatch');
select set_config('rq.native',(current_setting('rq.read')::jsonb->'dispatch')::text,true);
select is(pg_temp.rq(pg_temp.rq_body('close','none'))->>'effect','read_only','effects remain monotonic across attempts');
select set_config('rq.read',pg_temp.rq(pg_temp.rq_body('requeue','none'))::text,true);
select is(current_setting('rq.read')::jsonb->>'attempt','2','second read-only retry uses platform attempt count');
select set_config('rq.native',(current_setting('rq.read')::jsonb->'dispatch')::text,true);
select pg_temp.rq(pg_temp.rq_body('close','read_only'));
select is(pg_temp.rq(pg_temp.rq_body('requeue','read_only'))->>'state','refused','third read-only retry refused');
rollback to read_case;
select set_config('rq.native',current_setting('fp.channel'),true);
savepoint unknown_case;
select pg_temp.rq(pg_temp.rq_body('close','unknown'));
select is(pg_temp.rq(pg_temp.rq_body('requeue','unknown'))->>'state','refused','unknown never reruns');
select lives_ok($terminal$select atum_private.company_ai_complete_0323(current_setting('c323.controller')::uuid,current_setting('c323.executor')::uuid,(current_setting('rq.native')::jsonb->>'taskId')::uuid,(current_setting('rq.native')::jsonb->>'invocationId')::uuid,'uncertain',0)$terminal$,'unknown refusal can finish through existing terminal settlement');
rollback to unknown_case;
savepoint wallet_empty;
select pg_temp.rq(pg_temp.rq_body('close','none'));
select atum_private.cloud_admission_settle_outcome((current_setting('rq.native')::jsonb#>>'{grant,slice,cloudAdmissionReservationId}')::uuid,
 'complete:'||(current_setting('rq.native')::jsonb->>'invocationId'),'[]'::jsonb,0,'uncertain');
select ledger._hold(current_setting('c323.company')::uuid,(ledger._balances(current_setting('c323.company')::uuid)->>'available')::bigint,
 'usage','recovery-wallet-exhaustion',atum_private.company_ledger_accounts(current_setting('c323.company')::uuid));
select pg_temp.rq(pg_temp.rq_body('close','none'));
select set_config('rq.wallet_ops',(select count(*)::text from ledger.operations),true);
select is(pg_temp.rq(pg_temp.rq_body('requeue','none'))->>'state','refused','wallet exhaustion refuses fresh dispatch');
select is((select count(*) from atum_private.company_funding_reservations where task=(current_setting('rq.native')::jsonb->>'taskId')::uuid),1::bigint,'wallet failure creates no partial funding row');
select ok(not exists(select 1 from atum_private.company_funding_reservations f join ledger.holds h on h.id=f.hold where f.task=(current_setting('rq.native')::jsonb->>'taskId')::uuid and h.state='open'),'wallet failure leaks no task hold');
select ok((select stopped_at is not null from atum_private.cloud_model_grants where company_task=(current_setting('rq.native')::jsonb->>'taskId')::uuid),'wallet failure leaves grant closed');
select is((select count(*) from ledger.operations),current_setting('rq.wallet_ops')::bigint,'wallet refusal creates no ledger operation');
rollback to wallet_empty;
savepoint invented_check;
select pg_temp.rq(pg_temp.rq_body('close','side_effect_possible'));
select is(pg_temp.rq(pg_temp.rq_body('check','side_effect_possible',gen_random_uuid()))->>'state','refused','reviewer repro: CHECK cannot invent missing operation identity');
select ok((select operation_id is null from atum_private.company_agent_effects where task=(current_setting('rq.native')::jsonb->>'taskId')::uuid and attempt=0),'recovery never overwrites missing identity');
select is((select count(*) from atum_private.company_funding_reservations where task=(current_setting('rq.native')::jsonb->>'taskId')::uuid),1::bigint,'invented CHECK creates no new funding');
rollback to invented_check;
savepoint check_case;
select set_config('rq.op',gen_random_uuid()::text,true);
select pg_temp.rq(pg_temp.rq_body('close','side_effect_possible',current_setting('rq.op')::uuid));
select throws_ok(format('select pg_temp.rq(%L)',pg_temp.rq_body('check','side_effect_possible',gen_random_uuid())),
 'PT409','company_agent_native_conflict','CHECK refuses a different recorded operation');
select set_config('rq.check',pg_temp.rq(pg_temp.rq_body('check','side_effect_possible',current_setting('rq.op')::uuid))::text,true);
select is(current_setting('rq.check')::jsonb->>'mode','check','one CHECK read-back admitted');
select is(current_setting('rq.check')::jsonb#>>'{dispatch,recovery,operationId}',current_setting('rq.op'),'CHECK carries original read-back operation identity');
select set_config('rq.native',(current_setting('rq.check')::jsonb->'dispatch')::text,true);
select pg_temp.rq(pg_temp.rq_body('close','side_effect_possible',current_setting('rq.op')::uuid));
select is(pg_temp.rq(pg_temp.rq_body('check','side_effect_possible',current_setting('rq.op')::uuid))->>'state','refused','second CHECK refused');
select * from finish();
rollback;
