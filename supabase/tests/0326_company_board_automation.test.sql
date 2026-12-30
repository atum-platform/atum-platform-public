begin;
create extension if not exists pgtap with schema extensions;
select plan(21);

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_board_channel_checkpoints'::regclass,
  'atum_private.company_board_evidence_requests'::regclass,
  'atum_private.company_board_reminder_occurrences'::regclass)),
  'automation checkpoints, verified requests and reminders are private RLS state');
select is((select count(*)::text from unnest(array[
  'atum.company_board_work(uuid,text,uuid,uuid)',
  'atum.company_board_evidence(uuid,text,jsonb,jsonb)',
  'atum.company_board_reminders(uuid,text,uuid)',
  'atum.company_board_reminder_commit(uuid,text,jsonb)'
]) f where has_function_privilege('service_role',f,'EXECUTE')),'4',
  'service role receives exactly the frozen board controller entry points');
select ok(not has_table_privilege('service_role','atum_private.company_board_evidence_requests','SELECT')
  and not has_function_privilege('authenticated','atum.company_board_evidence(uuid,text,jsonb,jsonb)','EXECUTE'),
  'controller verification facts and automation state have no ambient access');

select set_config('a.owner',atum.matrix_resolve_principal('https://automation-0326.invalid','OWNER')->>'principal',true);
select set_config('a.member',atum.matrix_resolve_principal('https://automation-0326.invalid','MEMBER')->>'principal',true);
select set_config('a.company',(atum.company_workspace_command(current_setting('a.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Automation Company'))#>>'{company,id}'),true);
select set_config('a.tmp',atum.company_workspace_command(current_setting('a.owner')::uuid,'invite',
  current_setting('a.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('a.member'),'role','member'))::text,true);
select set_config('a.invite',atum.company_workspace_command(current_setting('a.member')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select set_config('a.tmp',atum.company_workspace_command(current_setting('a.member')::uuid,'accept',
  current_setting('a.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('a.invite')))::text,true);
select set_config('a.member_ref',atum_private.company_member_ref(current_setting('a.company')::uuid,
  current_setting('a.member')::uuid),true);
select set_config('a.general',(select id::text from atum_private.company_channels
  where company=current_setting('a.company')::uuid and system_key='default'),true);

select set_config('a.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('a.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
values(current_setting('a.controller')::uuid,repeat('c',64));
select set_config('a.manager',atum.company_channel_manager_assign(current_setting('a.controller')::uuid,
  repeat('c',64),'https://automation-0326.invalid','AUTOMANAGER','@auto-manager:matrix.invalid')::text,true);
update atum_private.company_channel_manager set trust='active',session_state='active',
  session_id='AUTOMANAGERSESSION',session_expires=clock_timestamp()+interval '1 hour'
  where singleton;
update atum_private.company_channels set state='active' where company=current_setting('a.company')::uuid
  and id=current_setting('a.general')::uuid;
update atum_private.company_channel_rooms room set create_attempted=true,room='!general:automation-0326.invalid',
  room_digest=repeat('a',64),policy_witness=repeat('b',64),
  reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
  reconciled_manager_epoch=1,reconciled_channel_state='active',
  reconciled_members=atum_private.company_channel_expected_members(room.company,room.channel),
  reconciled_exclusions=atum_private.company_channel_expected_exclusions(room.company,room.channel)
  from atum_private.company_workspaces w,atum_private.company_channels ch
  where room.company=current_setting('a.company')::uuid and room.channel=current_setting('a.general')::uuid
    and w.principal=room.company and ch.company=room.company and ch.id=room.channel;

-- P3 is assembled before 0326 in Release B. On the isolated P1 lane this
-- transaction-local shape exercises the already-frozen dependency without
-- claiming or modifying P3's migration; once P3 (0321) is assembled, the real
-- identity provider supplies the same ready binding instead.
do $cos_binding$ declare
  company_value uuid := current_setting('a.company')::uuid;
  controller_value uuid := current_setting('a.controller')::uuid;
  agent_value uuid;executor_value uuid;device_value text;
begin
  if to_regclass('atum_private.company_ai_agents') is null then
    create table atum_private.company_ai_agents(
      company uuid primary key,agent uuid not null,executor uuid not null,enabled boolean not null,
      revision bigint not null,state text not null,assignment_epoch bigint not null
    );
    agent_value:=gen_random_uuid();executor_value:=gen_random_uuid();
    insert into atum.principals(id,kind) values(agent_value,'agent');
    insert into atum_private.company_ai_agents values(company_value,agent_value,executor_value,
      true,1,'ready',2);
  else
    select j.agent,j.executor,j.device into agent_value,executor_value,device_value
      from atum_private.company_ai_identity_jobs j where j.company=company_value;
    if not found then
      agent_value:=gen_random_uuid();
      insert into atum.principals(id,kind) values(agent_value,'agent');
      insert into atum_private.company_ai_identity_jobs(company,agent,username)
        values(company_value,agent_value,'agent-'||substr(repeat('a1b2c3d4e5',2),1,20))
        returning executor,device into executor_value,device_value;
    end if;
    insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
      values(company_value,agent_value,'https://automation-0326.invalid','AUTOCOS0326',
        '@auto-cos:matrix.invalid');
    insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,kind)
      values(executor_value,company_value,device_value,gen_random_uuid(),'active',agent_value,'company_ai');
    insert into atum_private.company_ai_agents(company,agent,executor,enabled,revision,state,assignment_epoch)
      values(company_value,agent_value,executor_value,true,1,'ready',2);
  end if;
  if to_regclass('atum_private.company_ai_identity_jobs') is null then
    create table atum_private.company_ai_identity_jobs(company uuid primary key,controller uuid);
    insert into atum_private.company_ai_identity_jobs values(company_value,controller_value);
  else
    update atum_private.company_ai_identity_jobs set controller=controller_value
      where company=company_value;
  end if;
  perform set_config('a.agent',agent_value::text,true);
  perform set_config('a.executor',executor_value::text,true);
end $cos_binding$;

select is(jsonb_array_length(atum.company_board_work(current_setting('a.controller')::uuid,repeat('c',64),null,null)
  ->'items'),1,'ready channel and current CoS binding expose one evidence work item');
select set_config('a.event','$ambiguous:automation.invalid',true);
select set_config('a.action',repeat('1',64),true);
select set_config('a.ambiguous_request',gen_random_uuid()::text,true);
select set_config('a.ambiguous_input',jsonb_build_object('schemaVersion',1,'operation','propose',
  'requestId',current_setting('a.ambiguous_request'),'companyId',current_setting('a.company'),
  'channelId',current_setting('a.general'),'eventId',current_setting('a.event'),
  'actionDigest',current_setting('a.action'),'cardId',null,'expectedCardRevision',null,
  'proposal',jsonb_build_object('title','Maybe review launch','status','to_do'))::text,true);
select set_config('a.verified',jsonb_build_object('acceptanceKind','ambiguous','admissionGeneration',
  (select generation from atum_private.company_channel_admissions where company=current_setting('a.company')::uuid
    and channel=current_setting('a.general')::uuid and member=current_setting('a.member')::uuid),
  'agentPrincipal',current_setting('a.agent'),'at',to_char(clock_timestamp() at time zone 'UTC',
    'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'authorityGeneration',(select generation from atum_private.company_workspaces
      where principal=current_setting('a.company')::uuid),'channelGeneration',(select generation from atum_private.company_channels
      where company=current_setting('a.company')::uuid and id=current_setting('a.general')::uuid),
  'channelId',current_setting('a.general'),'companyId',current_setting('a.company'),
  'eventId',current_setting('a.event'),'factsStreamPosition',100,'memberPrincipal',current_setting('a.member'),
  'memberRef',current_setting('a.member_ref'),'observedStreamPosition',100,'revisionEventId',null,
  'scopeDigest',repeat('d',64),'threadRootEventId','$root:automation.invalid')::text,true);
select is(atum.company_board_evidence(current_setting('a.controller')::uuid,repeat('c',64),
  current_setting('a.ambiguous_input')::jsonb,current_setting('a.verified')::jsonb)#>>'{card,accepted}','false',
  'ambiguous CoS evidence remains Suggested and never becomes accepted');
select is(atum.company_board_evidence(current_setting('a.controller')::uuid,repeat('c',64),
  current_setting('a.ambiguous_input')::jsonb,current_setting('a.verified')::jsonb)->>'state','duplicate',
  'exact evidence replay returns duplicate without another card');
select is((select count(*)::text from atum_private.company_board_cards
  where company=current_setting('a.company')::uuid and title='Maybe review launch'),'1',
  'evidence replay creates no duplicate card');
select set_config('a.suggestion',(select id::text from atum_private.company_board_cards
  where company=current_setting('a.company')::uuid and title='Maybe review launch'),true);
select is(atum.company_board_command(current_setting('a.owner')::uuid,current_setting('a.company')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','accept',
    'cardId',current_setting('a.suggestion'),'expectedCardRevision',1,'status','to_do'))#>>'{card,accepted}',
  'true','only a human Accept makes the suggestion binding');

select set_config('a.event2','$self:automation.invalid',true);
select set_config('a.self_input',jsonb_build_object('schemaVersion',1,'operation','propose','requestId',gen_random_uuid(),
  'companyId',current_setting('a.company'),'channelId',current_setting('a.general'),'eventId',current_setting('a.event2'),
  'actionDigest',repeat('2',64),'cardId',null,'expectedCardRevision',null,
  'proposal',jsonb_build_object('title','Send launch notes','status','to_do'))::text,true);
select set_config('a.self_verified',jsonb_set(jsonb_set(current_setting('a.verified')::jsonb,
  '{acceptanceKind}','"explicit_self"'),'{eventId}',to_jsonb(current_setting('a.event2')))::text,true);
select set_config('a.self_result',atum.company_board_evidence(current_setting('a.controller')::uuid,repeat('c',64),
  current_setting('a.self_input')::jsonb,current_setting('a.self_verified')::jsonb)::text,true);
select is(current_setting('a.self_result')::jsonb#>>'{card,accepted}','true',
  'unambiguous affirmative self-commitment creates one accepted card');
select is(current_setting('a.self_result')::jsonb#>>'{card,primaryOwner}',current_setting('a.member_ref'),
  'self-commitment assigns only the attributable speaker');
select set_config('a.self_card',current_setting('a.self_result')::jsonb#>>'{card,cardId}',true);

select set_config('a.due_result',atum.company_board_command(current_setting('a.member')::uuid,
  current_setting('a.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
  'operation','patch','cardId',current_setting('a.self_card'),'expectedCardRevision',1,
  'patch',jsonb_build_object('due',jsonb_build_object('kind','instant',
    'at',to_char((clock_timestamp()-interval '1 minute') at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'timeZone','Asia/Ho_Chi_Minh','originalText','one minute ago'))))::text,true);
select is((select count(*)::text from atum_private.company_board_reminder_occurrences
  where company=current_setting('a.company')::uuid and card=current_setting('a.self_card')::uuid),'2',
  'one due and one overdue occurrence are created for one due revision');
select ok((select extract(isodow from occurrence_at at time zone 'Asia/Ho_Chi_Minh')<=5
    and (occurrence_at at time zone 'Asia/Ho_Chi_Minh')::time>=time '09:00'
    and (occurrence_at at time zone 'Asia/Ho_Chi_Minh')::time<time '18:00'
    from atum_private.company_board_reminder_occurrences where company=current_setting('a.company')::uuid
      and card=current_setting('a.self_card')::uuid and kind='due'),
  'due reminder is deferred into the weekday 09:00-18:00 permitted window');
update atum_private.company_board_reminder_occurrences set occurrence_at=clock_timestamp()-interval '1 minute'
  where company=current_setting('a.company')::uuid and card=current_setting('a.self_card')::uuid and kind='due';
select set_config('a.tmp',atum.company_board_command(current_setting('a.member')::uuid,
  current_setting('a.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
  'operation','patch','cardId',current_setting('a.self_card'),'expectedCardRevision',2,
  'patch',jsonb_build_object('status','in_progress')))::text,true);
select is((select count(*)::text from atum_private.company_board_reminder_occurrences
  where company=current_setting('a.company')::uuid and card=current_setting('a.self_card')::uuid),'2',
  'trivial status update does not reset reminder caps or duplicate occurrences');
select set_config('a.reminders',atum.company_board_reminders(current_setting('a.controller')::uuid,
  repeat('c',64),null)::text,true);
select is(jsonb_array_length(current_setting('a.reminders')::jsonb->'items'),1,
  'only the due occurrence is claimable before next-working-day overdue time');
select set_config('a.occurrence',current_setting('a.reminders')::jsonb#>>'{items,0,occurrenceId}',true);
select is(atum.company_board_reminder_commit(current_setting('a.controller')::uuid,repeat('c',64),
  jsonb_build_object('schemaVersion',1,'occurrenceId',current_setting('a.occurrence'),
    'cardId',current_setting('a.self_card'),'cardRevision',3,'reminderKind','due','outcome','published',
    'publishedEvent','$reminder:automation.invalid'))->>'recorded','true',
  'current due reminder commits one template publication');
select is(atum.company_board_reminder_commit(current_setting('a.controller')::uuid,repeat('c',64),
  jsonb_build_object('schemaVersion',1,'occurrenceId',current_setting('a.occurrence'),
    'cardId',current_setting('a.self_card'),'cardRevision',3,'reminderKind','due','outcome','published',
    'publishedEvent','$reminder:automation.invalid'))->>'recorded','true',
  'exact reminder commit replay is deduplicated');
select is((select count(*)::text from atum_private.company_board_reminder_occurrences
  where company=current_setting('a.company')::uuid and card=current_setting('a.self_card')::uuid and state='published'),'1',
  'one occurrence produces at most one published reminder');

select set_config('a.tmp',atum.company_board_command(current_setting('a.owner')::uuid,current_setting('a.company')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','archive',
    'cardId',current_setting('a.suggestion'),'expectedCardRevision',2,'archived',true))::text,true);
select is(atum.company_board_evidence(current_setting('a.controller')::uuid,repeat('c',64),
  jsonb_set(current_setting('a.ambiguous_input')::jsonb,'{requestId}',to_jsonb(gen_random_uuid())),
  current_setting('a.verified')::jsonb)->>'state','ignored',
  'archive suppression prevents evidence replay from recreating an unwanted card');
select is((select count(*)::text from atum_private.company_board_cards
  where company=current_setting('a.company')::uuid and title='Maybe review launch'),'1',
  'suppressed evidence replay retains one archived audit record, not a duplicate card');

update atum_private.company_ai_agents set enabled=false,state='paused'
  where company=current_setting('a.company')::uuid;
select is(jsonb_array_length(atum.company_board_reminders(current_setting('a.controller')::uuid,
  repeat('c',64),null)->'items'),0,'Company AI off pauses automatic reminders while board rows remain');
update atum_private.company_memberships set state='removed',accepted_at=null
  where company=current_setting('a.company')::uuid and member=current_setting('a.member')::uuid;
select is(jsonb_array_length(atum.company_board_work(current_setting('a.controller')::uuid,
  repeat('c',64),null,null)->'items'),0,'offboarding and AI pause expose no further evidence work');

select * from finish();
rollback;
