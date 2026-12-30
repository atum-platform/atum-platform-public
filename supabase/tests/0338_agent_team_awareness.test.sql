begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_ai_proactive_state'::regclass,
  'atum_private.company_ai_proactive_claims'::regclass,
  'atum_private.company_ai_proactive_watermarks'::regclass,
  'atum_private.company_ai_proactive_findings'::regclass,
  'atum_private.company_ai_proactive_requests'::regclass,
  'atum_private.company_ai_proactive_setting_requests'::regclass)),
  'all proactive state is RLS-fenced');
select ok(not has_table_privilege('service_role','atum_private.company_ai_proactive_claims','SELECT')
  and not has_table_privilege('ledger_service','atum_private.company_ai_proactive_findings','SELECT'),
  'API and ledger roles have no ambient proactive state access');
select is((select count(*)::text from unnest(array[
  'atum.agent_chat_company_spaces(uuid,text[])',
  'atum.company_ai_proactive_read(uuid,uuid)',
  'atum.company_ai_proactive_configure(uuid,uuid,jsonb)',
  'atum.company_ai_proactive(uuid,text,uuid,jsonb,jsonb)'
]) f where has_function_privilege('service_role',f,'EXECUTE')),'4',
  'service role receives only the four 0338 entry points');
select ok(not has_function_privilege('service_role',
  'atum_private.company_ai_proactive_window(timestamptz,text)','EXECUTE'),
  'quiet-hour calculation remains private');
select is(atum_private.company_ai_proactive_window('2026-10-28 21:30:00+00'::timestamptz,'UTC'),
  '2026-10-29 08:00:00+00'::timestamptz,'quiet hours defer to the next local 08:00');
select is(atum_private.company_ai_proactive_window('2026-10-28 12:00:00+00'::timestamptz,'UTC'),
  '2026-10-28 12:00:00+00'::timestamptz,'the daytime window admits work immediately');
select has_pk('atum_private','company_ai_proactive_findings',
  'finding digests have a company-scoped primary-key dedupe fence');

select set_config('c338.issuer','https://agent-team-awareness.invalid/'||gen_random_uuid(),true);
select set_config('c338.owner_subject','owner'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('c338.owner',atum.matrix_resolve_principal(
  current_setting('c338.issuer'),current_setting('c338.owner_subject'))->>'principal',true);
select set_config('c338.tmp',atum.matrix_human_user_record(current_setting('c338.owner')::uuid,
  current_setting('c338.issuer'),current_setting('c338.owner_subject'),'@c338-owner:matrix.invalid')::text,true);
select set_config('c338.company',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('c338.company')::uuid,'organization');
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner)
values(current_setting('c338.company')::uuid,current_setting('c338.issuer'),'Studio 338',
  current_setting('c338.owner')::uuid,current_setting('c338.owner')::uuid);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
values(current_setting('c338.company')::uuid,current_setting('c338.owner')::uuid,'admin','active',
  current_setting('c338.owner')::uuid,clock_timestamp(),1);

select set_config('c338.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('c338.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
values(current_setting('c338.controller')::uuid,repeat('3',64));
select set_config('c338.work',atum.company_ai_assignment_work(
  current_setting('c338.controller')::uuid,repeat('3',64),null)::text,true);
select set_config('c338.agent',current_setting('c338.work')::jsonb#>>'{_identityWork,0,agentPrincipal}',true);
select set_config('c338.executor',current_setting('c338.work')::jsonb#>>'{_identityWork,0,executorId}',true);
select set_config('c338.bound',atum.company_ai_identity_bound(current_setting('c338.controller')::uuid,repeat('3',64),
  current_setting('c338.company')::uuid,current_setting('c338.agent')::uuid,current_setting('c338.executor')::uuid,
  current_setting('c338.issuer'),'C338COS','@c338-cos:matrix.invalid')::text,true);
update atum.matrix_executors set state='active',session_id='C338SESSION',expires_at=clock_timestamp()+interval '1 hour'
  where id=current_setting('c338.executor')::uuid;
update atum_private.cloud_enrollments set state='active',trust='trusted'
  where executor=current_setting('c338.executor')::uuid;

select is((select count(*)::text from atum_private.company_ai_proactive_state
  where company=current_setting('c338.company')::uuid),'1',
  'binding a company CoS creates one default proactive state');
select is(atum.company_ai_proactive_read(current_setting('c338.owner')::uuid,current_setting('c338.company')::uuid)
  ->>'enabled','true','proactive mode defaults on per company');
select is(atum.company_ai_proactive_read(current_setting('c338.owner')::uuid,current_setting('c338.company')::uuid)
  #>>'{quietHours,startHour}','21','the company setting exposes the fixed quiet start');
select is(atum.company_ai_proactive_read(current_setting('c338.owner')::uuid,current_setting('c338.company')::uuid)
  #>>'{quietHours,endHour}','8','the company setting exposes the fixed quiet end');

select set_config('c338.channel',gen_random_uuid()::text,true);
insert into atum_private.company_channels(id,company,display_name,state,created_by)
values(current_setting('c338.channel')::uuid,current_setting('c338.company')::uuid,'Launch','active',
  current_setting('c338.owner')::uuid);
insert into atum_private.company_channel_admission_counters(company,channel,member,generation)
values(current_setting('c338.company')::uuid,current_setting('c338.channel')::uuid,current_setting('c338.owner')::uuid,1);
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
values(current_setting('c338.company')::uuid,current_setting('c338.channel')::uuid,current_setting('c338.owner')::uuid,1,1,'active');
select set_config('c338.manager',atum.company_channel_manager_assign(current_setting('c338.controller')::uuid,
  repeat('3',64),current_setting('c338.issuer'),'C338MANAGER','@c338-manager:matrix.invalid')::text,true);
update atum_private.company_channel_manager set session_state='active',session_id='C338MANAGERSESSION',
  session_expires=clock_timestamp()+interval '1 hour',trust='active' where singleton;
update atum_private.company_channel_rooms room set create_attempted=true,room='!c338-launch:matrix.invalid',
  room_digest=repeat('a',64),policy_witness=repeat('b',64),reconciled_authority_generation=w.generation,
  reconciled_channel_generation=ch.generation,reconciled_manager_epoch=manager.assignment_epoch,reconciled_channel_state='active',
  reconciled_members=array[current_setting('c338.owner')::uuid],reconciled_exclusions='{}'
from atum_private.company_workspaces w,atum_private.company_channels ch,atum_private.company_channel_manager manager
where room.company=current_setting('c338.company')::uuid and room.channel=current_setting('c338.channel')::uuid
  and w.principal=room.company and ch.company=room.company and ch.id=room.channel and manager.singleton;
update atum_private.company_ai_channel_memberships set reconciled_scope_digest=repeat('c',64),
  room='!c338-launch:matrix.invalid',policy_witness=repeat('d',64),desired=true
where company=current_setting('c338.company')::uuid and channel=current_setting('c338.channel')::uuid;
insert into atum_private.company_ai_service_observations(company,channel,principal,kind,user_id,membership,
  join_event,manager_assignment_epoch,combined_scope_digest,room,policy_witness)
values(current_setting('c338.company')::uuid,current_setting('c338.channel')::uuid,current_setting('c338.agent')::uuid,
  'company_cos','@c338-cos:matrix.invalid','join','$c338-cos',
  (select assignment_epoch from atum_private.company_channel_manager where singleton),
  repeat('c',64),'!c338-launch:matrix.invalid',repeat('d',64));

select set_config('c338.conversation',gen_random_uuid()::text,true);
insert into atum_private.company_conversations(id,company,kind,state,participant_digest,created_by)
values(current_setting('c338.conversation')::uuid,current_setting('c338.company')::uuid,'dm','active',repeat('e',64),
  current_setting('c338.owner')::uuid);
insert into atum_private.company_conversation_participants(company,conversation,member,admission_epoch)
values(current_setting('c338.company')::uuid,current_setting('c338.conversation')::uuid,
  current_setting('c338.owner')::uuid,1);
insert into atum_private.company_conversation_rooms(company,conversation,room,create_state,room_digest,
  reconciled_authority_generation,reconciled_generation,reconciled_manager_epoch,reconciled_state,
  reconciled_members,reconciled_exclusions,policy_witness)
values(current_setting('c338.company')::uuid,current_setting('c338.conversation')::uuid,
  '!c338-dm:matrix.invalid','bound',repeat('f',64),1,1,1,'active',
  array[current_setting('c338.owner')::uuid],'{}',repeat('1',64));

select is(atum.agent_chat_company_spaces(current_setting('c338.owner')::uuid,
  array['!c338-launch:matrix.invalid','!c338-dm:matrix.invalid','!personal:matrix.invalid'])
  #>>'{!c338-launch:matrix.invalid,kind}','company','a Team Space channel is labelled company');
select is(atum.agent_chat_company_spaces(current_setting('c338.owner')::uuid,
  array['!c338-launch:matrix.invalid','!c338-dm:matrix.invalid','!personal:matrix.invalid'])
  #>>'{!c338-dm:matrix.invalid,name}','Studio 338','a current company DM carries the company name');
select ok(not (atum.agent_chat_company_spaces(current_setting('c338.owner')::uuid,
  array['!c338-launch:matrix.invalid','!c338-dm:matrix.invalid','!personal:matrix.invalid']) ? '!personal:matrix.invalid'),
  'a personal room remains byte-compatible and unlabelled');
select throws_ok(format('select atum.agent_chat_company_spaces(%L,array[%L,%L])',
  current_setting('c338.owner'),'!same:matrix.invalid','!same:matrix.invalid'),
  'P0001','matrix_invalid','duplicate room ids are refused instead of ambiguously mapped');

select set_config('c338.holder',gen_random_uuid()::text,true);
select set_config('c338.lease',atum.company_ai_controller(current_setting('c338.controller')::uuid,repeat('3',64),
  current_setting('c338.executor')::uuid,'lease',jsonb_build_object('schemaVersion',1,'operation','acquire',
    'assignmentEpoch',1,'homeEpoch',1,'holderId',current_setting('c338.holder')::uuid))::text,true);
select set_config('c338.lease_token',current_setting('c338.lease')::jsonb->>'leaseToken',true);

select set_config('c338.claim_missing_zone',atum.company_ai_proactive(current_setting('c338.controller')::uuid,repeat('3',64),
  current_setting('c338.executor')::uuid,jsonb_build_object('profile','atum.company-ai/1.1','operation','claim',
    'requestId',gen_random_uuid(),'leaseToken',current_setting('c338.lease_token')),null)::text,true);
select is(current_setting('c338.claim_missing_zone')::jsonb->>'reason','missing_time_zone',
  'a proactive scan fails closed until the company owner has a time zone');
select set_config('c338.zone',(select name from pg_timezone_names
  where extract(hour from clock_timestamp() at time zone name) between 10 and 18 order by name limit 1),true);
insert into atum_private.owner_time_zones(owner,zone)
values(current_setting('c338.owner')::uuid,current_setting('c338.zone'));
update atum_private.company_ai_proactive_state set next_due_at=clock_timestamp()-interval '1 second'
  where company=current_setting('c338.company')::uuid;
select set_config('c338.claim_request',gen_random_uuid()::text,true);
select set_config('c338.claim',atum.company_ai_proactive(current_setting('c338.controller')::uuid,repeat('3',64),
  current_setting('c338.executor')::uuid,jsonb_build_object('profile','atum.company-ai/1.1','operation','claim',
    'requestId',current_setting('c338.claim_request')::uuid,'leaseToken',current_setting('c338.lease_token')),null)::text,true);
select is(current_setting('c338.claim')::jsonb->>'decision','claimed','an eligible current CoS channel is claimed');
select is(current_setting('c338.claim')::jsonb->>'roomId','!c338-launch:matrix.invalid',
  'the claim exposes only the current joined company channel');
select is(current_setting('c338.claim')::jsonb->>'maxEvents','20','the channel read is bounded to twenty events');
select is(current_setting('c338.claim')::jsonb->>'maxCharacters','8000','the channel read is bounded to eight thousand characters');
select is(atum.company_ai_proactive(current_setting('c338.controller')::uuid,repeat('3',64),
  current_setting('c338.executor')::uuid,jsonb_build_object('profile','atum.company-ai/1.1','operation','claim',
    'requestId',current_setting('c338.claim_request')::uuid,'leaseToken',current_setting('c338.lease_token')),null),
  current_setting('c338.claim')::jsonb,'a lost claim response replays exactly');
select set_config('c338.settle_none',atum.company_ai_proactive(current_setting('c338.controller')::uuid,repeat('3',64),
  current_setting('c338.executor')::uuid,jsonb_build_object('profile','atum.company-ai/1.1','operation','settle',
    'requestId',gen_random_uuid(),'leaseToken',current_setting('c338.lease_token'),
    'claimId',(current_setting('c338.claim')::jsonb->>'claimId')::uuid,'roomId','!c338-launch:matrix.invalid',
    'checkpoint',jsonb_build_object('eventId','$checkpoint-none','atMs',1700000000000),
    'disposition','none'),null)::text,true);
select is(current_setting('c338.settle_none')::jsonb->>'state','none','a no-offer scan settles without queueing work');
select is((select checks_used::text from atum_private.company_ai_proactive_state
  where company=current_setting('c338.company')::uuid),'1','a settled scan consumes one daily source check');
select is((select event from atum_private.company_ai_proactive_watermarks
  where company=current_setting('c338.company')::uuid and channel=current_setting('c338.channel')::uuid),
  '$checkpoint-none','settlement advances the bounded channel watermark');

update atum_private.company_ai_proactive_state set next_due_at=clock_timestamp()-interval '1 second'
  where company=current_setting('c338.company')::uuid;
select set_config('c338.claim_offer',atum.company_ai_proactive(current_setting('c338.controller')::uuid,repeat('3',64),
  current_setting('c338.executor')::uuid,jsonb_build_object('profile','atum.company-ai/1.1','operation','claim',
    'requestId',gen_random_uuid(),'leaseToken',current_setting('c338.lease_token')),null)::text,true);
select set_config('c338.offer_request',gen_random_uuid()::text,true);
select set_config('c338.offer',atum.company_ai_proactive(current_setting('c338.controller')::uuid,repeat('3',64),
  current_setting('c338.executor')::uuid,jsonb_build_object('profile','atum.company-ai/1.1','operation','settle',
    'requestId',current_setting('c338.offer_request')::uuid,'leaseToken',current_setting('c338.lease_token'),
    'claimId',(current_setting('c338.claim_offer')::jsonb->>'claimId')::uuid,'roomId','!c338-launch:matrix.invalid',
    'checkpoint',jsonb_build_object('eventId','$offer-event','atMs',1700000001000),'disposition','offer',
    'offer',jsonb_build_object('eventId','$offer-event','findingHash',repeat('9',64))),
  jsonb_build_object('schemaVersion',1,'companyId',current_setting('c338.company'),'channelId',current_setting('c338.channel'),
    'roomId','!c338-launch:matrix.invalid','eventId','$offer-event','threadRootEventId','$offer-event','inReplyToEventId',null,
    'senderPrincipal',current_setting('c338.owner'),'senderMemberRef',atum_private.company_member_ref(
      current_setting('c338.company')::uuid,current_setting('c338.owner')::uuid),'senderUserId','@c338-owner:matrix.invalid',
    'agentPrincipal',current_setting('c338.agent'),'agentUserId','@c338-cos:matrix.invalid','relation','top_level',
    'eventType','m.room.message','messageType','m.text','original',true,'mentionedAgent',false,
    'requesterMembershipEpoch',1,'channelAdmissionGeneration',1,'authorityGeneration',1,'channelGeneration',1,
    'observedStreamPosition',20,'factsStreamPosition',20))::text,true);
select is(current_setting('c338.offer')::jsonb->>'state','queued',
  'an unmentioned verified event queues one proactive offer on the existing Company AI run path');
select is((select origin_kind from atum_private.company_ai_runs
  where task=(current_setting('c338.offer')::jsonb->>'taskId')::uuid),'proactive_offer',
  'the queued run is explicitly distinguished from a mention');
select is((select count(*)::text from atum_private.cloud_agent_queue
  where agent_principal=current_setting('c338.agent')::uuid and event_id='$offer-event'),'1',
  'the offer reuses the canonical company agent queue');
select is((select offers_used::text from atum_private.company_ai_proactive_state
  where company=current_setting('c338.company')::uuid),'1','queue admission consumes one of two daily offers');
select is((select count(*)::text from atum_private.company_ai_proactive_findings
  where company=current_setting('c338.company')::uuid and finding_hash=repeat('9',64)),'1',
  'the semantic finding is deduped for seven days');

select set_config('c338.off_request',gen_random_uuid()::text,true);
select is(atum.company_ai_proactive_configure(current_setting('c338.owner')::uuid,current_setting('c338.company')::uuid,
  jsonb_build_object('profile','atum.company-ai/1.1','requestId',current_setting('c338.off_request')::uuid,
    'expectedRevision',1,'enabled',false))->>'enabled','false','the company owner can disable proactive mode');
select is(atum.company_ai_proactive_configure(current_setting('c338.owner')::uuid,current_setting('c338.company')::uuid,
  jsonb_build_object('profile','atum.company-ai/1.1','requestId',current_setting('c338.off_request')::uuid,
    'expectedRevision',1,'enabled',false))->>'revision','2','the exact setting write replays its result');
select throws_ok(format('select atum.company_ai_proactive_configure(%L,%L,%L::jsonb)',
  current_setting('c338.owner'),current_setting('c338.company'),jsonb_build_object(
    'profile','atum.company-ai/1.1','requestId',current_setting('c338.off_request')::uuid,
    'expectedRevision',1,'enabled',true)::text),
  'PT409','matrix_request_conflict','a setting request id cannot be redirected');

select * from finish();
rollback;
