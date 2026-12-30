begin;
create extension if not exists pgtap with schema extensions;
select plan(37);

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_project_reader_source_checkpoints'::regclass)),
  'the trusted source checkpoint store is private RLS state');
select is((select count(*)::text from unnest(array[
  'atum.company_project_reader_snapshot_v41(uuid,text,uuid,jsonb)',
  'atum.company_project_reader_checkpoint_source_v41(uuid,text,uuid,jsonb)',
  'atum.company_project_reader_checkpoint_read_v41(uuid,text,uuid,jsonb)',
  'atum.company_project_reader_checkpoint_record_v41(uuid,text,uuid,jsonb)',
  'atum.company_board_reminders_v11(uuid,text,uuid)',
  'atum.company_board_reminder_commit_v11(uuid,text,jsonb)'
]) f where has_function_privilege('service_role',f,'EXECUTE')),'6',
  'service role receives exactly the new controller entry points');
select ok(not has_table_privilege('service_role','atum_private.company_project_reader_source_checkpoints','SELECT')
  and not has_function_privilege('authenticated','atum.company_project_reader_snapshot_v41(uuid,text,uuid,jsonb)','EXECUTE'),
  'checkpoint rows and facts have no ambient access');
select ok(to_regprocedure('atum.company_board_reminders(uuid,text,uuid)') is not null
  and to_regprocedure('atum.company_board_reminder_commit(uuid,text,jsonb)') is not null,
  'the frozen v1 reminder entry points remain present');

select set_config('a.owner',atum.matrix_resolve_principal('https://facts-0329.invalid','OWNER')->>'principal',true);
select set_config('a.member',atum.matrix_resolve_principal('https://facts-0329.invalid','MEMBER')->>'principal',true);
select set_config('a.company',(atum.company_workspace_command(current_setting('a.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Facts Company'))#>>'{company,id}'),true);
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
insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user)
  values(current_setting('a.member')::uuid,'https://facts-0329.invalid','MEMBER',
    '@facts-member:facts-0329.invalid');
select set_config('a.general',(select id::text from atum_private.company_channels
  where company=current_setting('a.company')::uuid and system_key='default'),true);

select set_config('a.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('a.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('a.controller')::uuid,repeat('c',64));
select set_config('a.manager',atum.company_channel_manager_assign(current_setting('a.controller')::uuid,
  repeat('c',64),'https://facts-0329.invalid','FACTSMANAGER','@facts-manager:matrix.invalid')::text,true);
update atum_private.company_channel_manager set trust='active',session_state='active',
  session_id='FACTSMANAGERSESSION',session_expires=clock_timestamp()+interval '1 hour' where singleton;
update atum_private.company_channels set state='active' where company=current_setting('a.company')::uuid
  and id=current_setting('a.general')::uuid;
update atum_private.company_channel_rooms room set create_attempted=true,room='!facts:facts-0329.invalid',
  room_digest=repeat('a',64),policy_witness=repeat('b',64),
  reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
  reconciled_manager_epoch=1,reconciled_channel_state='active',
  reconciled_members=atum_private.company_channel_expected_members(room.company,room.channel),
  reconciled_exclusions=atum_private.company_channel_expected_exclusions(room.company,room.channel)
  from atum_private.company_workspaces w,atum_private.company_channels ch
  where room.company=current_setting('a.company')::uuid and room.channel=current_setting('a.general')::uuid
    and w.principal=room.company and ch.company=room.company and ch.id=room.channel;

-- The release-assembled 0321 dependency is exercised as a transaction-local
-- shape, exactly as 0326's isolated pgTAP does; when the real P3 provider is
-- present, its durable identity reservation supplies the same ready binding.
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
      values(company_value,agent_value,'https://facts-0329.invalid','FACTSCOS0329',
        '@facts-cos:matrix.invalid');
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
  perform set_config('a.cosexecutor',executor_value::text,true);
end $cos_binding$;

insert into atum_private.company_projects(company,display_name,created_by)
  values(current_setting('a.company')::uuid,'Launch',current_setting('a.owner')::uuid);
select set_config('a.project',(select id::text from atum_private.company_projects
  where company=current_setting('a.company')::uuid and display_name='Launch'),true);
insert into atum_private.company_project_members
  values(current_setting('a.company')::uuid,current_setting('a.project')::uuid,current_setting('a.owner')::uuid);
update atum_private.company_channels set project=current_setting('a.project')::uuid
  where company=current_setting('a.company')::uuid and id=current_setting('a.general')::uuid;
update atum_private.company_channel_rooms room set create_attempted=true,room='!facts:facts-0329.invalid',
  room_digest=repeat('a',64),policy_witness=repeat('b',64),
  reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
  reconciled_manager_epoch=(select assignment_epoch from atum_private.company_channel_manager where singleton),
  reconciled_channel_state='active',
  reconciled_members=atum_private.company_channel_expected_members(room.company,room.channel),
  reconciled_exclusions=atum_private.company_channel_expected_exclusions(room.company,room.channel)
  from atum_private.company_workspaces w,atum_private.company_channels ch
  where room.company=current_setting('a.company')::uuid and room.channel=current_setting('a.general')::uuid
    and w.principal=room.company and ch.company=room.company and ch.id=room.channel;
select set_config('a.tmp',atum.company_project_sources_command(current_setting('a.owner')::uuid,
  current_setting('a.company')::uuid,current_setting('a.project')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','include_channel',
    'expectedSourceGeneration',0,'channelId',current_setting('a.general')))::text,true);
select set_config('a.source',(select id::text from atum_private.company_project_sources
  where company=current_setting('a.company')::uuid and project=current_setting('a.project')::uuid
    and kind='channel' and state='active'),true);

select set_config('a.reader',atum.company_project_reader_assign(current_setting('a.controller')::uuid,
  repeat('c',64),current_setting('a.company')::uuid,current_setting('a.project')::uuid,
  'https://facts-0329.invalid','FACTSREADER','@facts-reader:matrix.invalid')::text,true);
select set_config('a.executor',(select executor::text from atum_private.company_project_readers
  where company=current_setting('a.company')::uuid and project=current_setting('a.project')::uuid),true);
update atum_private.company_project_readers set trust='active',session_state='active',
  session_id='FACTSREADERSESSION',session_expires=clock_timestamp()+interval '1 hour'
  where executor=current_setting('a.executor')::uuid;
update atum_private.company_project_reader_memberships rm set reconciled_desired=true,
  reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
  reconciled_source_generation=ss.generation,reconciled_assignment_epoch=r.assignment_epoch,
  reconciled_room='!facts:facts-0329.invalid',policy_witness=repeat('e',64)
  from atum_private.company_workspaces w,atum_private.company_channels ch,
    atum_private.company_project_source_sets ss,atum_private.company_project_readers r
  where rm.reader=current_setting('a.executor')::uuid and rm.source=current_setting('a.source')::uuid
    and w.principal=current_setting('a.company')::uuid
    and ch.company=current_setting('a.company')::uuid and ch.id=current_setting('a.general')::uuid
    and ss.company=current_setting('a.company')::uuid and ss.project=current_setting('a.project')::uuid
    and r.executor=current_setting('a.executor')::uuid;

-- One accepted human card and one Suggested CoS card in the project.
select set_config('a.card',gen_random_uuid()::text,true);
select set_config('a.tmp',atum.company_board_command(current_setting('a.owner')::uuid,
  current_setting('a.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','create','cardId',current_setting('a.card'),'title','Send launch draft',
    'projectId',current_setting('a.project')))::text,true);
select set_config('a.tmp',atum.company_board_command(current_setting('a.owner')::uuid,
  current_setting('a.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','patch','cardId',current_setting('a.card'),'expectedCardRevision',1,
    'patch',jsonb_build_object('owners',jsonb_build_array(current_setting('a.member_ref')),
      'primaryOwner',current_setting('a.member_ref'),'participants','[]'::jsonb,
      'due',jsonb_build_object('kind','instant',
        'at',to_char((clock_timestamp()-interval '1 minute') at time zone 'UTC',
          'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'timeZone','Asia/Ho_Chi_Minh',
        'originalText','one minute ago'))))::text,true);

select set_config('a.event','$suggestion:facts-0329.invalid',true);
select set_config('a.action',repeat('1',64),true);
select set_config('a.suggestion_input',jsonb_build_object('schemaVersion',1,'operation','propose',
  'requestId',gen_random_uuid(),'companyId',current_setting('a.company'),
  'channelId',current_setting('a.general'),'eventId',current_setting('a.event'),
  'actionDigest',current_setting('a.action'),'cardId',null,'expectedCardRevision',null,
  'proposal',jsonb_build_object('title','Book the venue','status','suggested',
    'projectId',current_setting('a.project')))::text,true);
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
  'scopeDigest',repeat('d',64),'threadRootEventId','$root:facts-0329.invalid')::text,true);
select set_config('a.suggestion',atum.company_board_evidence(current_setting('a.controller')::uuid,
  repeat('c',64),current_setting('a.suggestion_input')::jsonb,current_setting('a.verified')::jsonb)::text,true);

select set_config('a.snapshot_input',jsonb_build_object('schemaVersion',4,
  'companyId',current_setting('a.company'),'projectId',current_setting('a.project'),
  'authorityGeneration',(select generation from atum_private.company_workspaces
    where principal=current_setting('a.company')::uuid),
  'sourceGeneration',(select generation from atum_private.company_project_source_sets
    where company=current_setting('a.company')::uuid and project=current_setting('a.project')::uuid),
  'publicationGeneration',(select publication_generation from atum_private.company_project_sources
    where id=current_setting('a.source')::uuid),
  'assignmentEpoch',(select assignment_epoch from atum_private.company_project_readers
    where executor=current_setting('a.executor')::uuid),
  'executorId',current_setting('a.executor')::text)::text,true);
select set_config('a.snapshot',atum.company_project_reader_snapshot_v41(current_setting('a.controller')::uuid,
  repeat('c',64),current_setting('a.executor')::uuid,current_setting('a.snapshot_input')::jsonb)::text,true);

select is(current_setting('a.snapshot')::jsonb->>'displayName','Launch',
  'the project snapshot carries the project display name');
select is(jsonb_array_length(current_setting('a.snapshot')::jsonb->'acceptedTasks'),1,
  'the snapshot carries one accepted board task');
select is(jsonb_array_length(current_setting('a.snapshot')::jsonb->'suggestedTasks'),1,
  'the snapshot carries one Suggested board task');
select is(current_setting('a.snapshot')::jsonb->>'cardRevisionDigest',
  encode(extensions.digest(convert_to(jsonb_build_object(
    'accepted',current_setting('a.snapshot')::jsonb->'acceptedTasks',
    'suggested',current_setting('a.snapshot')::jsonb->'suggestedTasks')::text,'UTF8'),'sha256'),'hex'),
  'the returned digest is exactly the card vector digest');
select is(current_setting('a.snapshot')::jsonb->>'cardRevisionDigest',
  atum_private.company_project_board_snapshot_v4(current_setting('a.company')::uuid,
    current_setting('a.project')::uuid)->>'cardRevisionDigest',
  'the returned digest is the same digest the summary commit checks');
select throws_ok(format('select atum.company_project_reader_snapshot_v41(%L,%L,%L,%L::jsonb)',
  current_setting('a.controller'),repeat('c',64),current_setting('a.executor'),
  (current_setting('a.snapshot_input')::jsonb||jsonb_build_object('companyId',gen_random_uuid()))::text),
  'P0001','matrix_denied','another company is refused');
select throws_ok(format('select atum.company_project_reader_snapshot_v41(%L,%L,%L,%L::jsonb)',
  current_setting('a.controller'),repeat('c',64),current_setting('a.executor'),
  (current_setting('a.snapshot_input')::jsonb||jsonb_build_object('projectId',gen_random_uuid()))::text),
  'P0001','matrix_denied','another project is refused');

select set_config('a.checkpoint_input',jsonb_build_object('schemaVersion',4,
  'companyId',current_setting('a.company'),'projectId',current_setting('a.project'),
  'sourceId',current_setting('a.source'),'sourceEpoch',(select source_epoch from atum_private.company_project_sources
    where id=current_setting('a.source')::uuid),
  'authorityGeneration',(select generation from atum_private.company_workspaces
    where principal=current_setting('a.company')::uuid),
  'sourceGeneration',(select generation from atum_private.company_project_source_sets
    where company=current_setting('a.company')::uuid and project=current_setting('a.project')::uuid),
  'publicationGeneration',(select publication_generation from atum_private.company_project_sources
    where id=current_setting('a.source')::uuid),
  'assignmentEpoch',(select assignment_epoch from atum_private.company_project_readers
    where executor=current_setting('a.executor')::uuid),
  'executorId',current_setting('a.executor')::text)::text,true);
select is(atum.company_project_reader_checkpoint_source_v41(current_setting('a.controller')::uuid,
  repeat('c',64),current_setting('a.executor')::uuid,current_setting('a.checkpoint_input')::jsonb)->>'roomId',
  '!facts:facts-0329.invalid','the platform-only target names the exact ready room');
select set_config('a.record_input',(current_setting('a.checkpoint_input')::jsonb||jsonb_build_object(
  'observedStreamPosition',100,'factsStreamPosition',100,
  'observedAt',to_char(clock_timestamp() at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'checkpointValidUntil',to_char((clock_timestamp()+interval '4 minutes') at time zone 'UTC',
    'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'provenance','matrix_sync','syncTokenDigest',repeat('f',64)))::text,true);
select is(atum.company_project_reader_checkpoint_record_v41(current_setting('a.controller')::uuid,
  repeat('c',64),current_setting('a.executor')::uuid,current_setting('a.record_input')::jsonb)->>'state',
  'caught_up','a trusted sync record stores numeric positions');
select is(atum.company_project_reader_checkpoint_read_v41(current_setting('a.controller')::uuid,
  repeat('c',64),current_setting('a.executor')::uuid,current_setting('a.checkpoint_input')::jsonb)->>'factsStreamPosition',
  '100','the read returns the stored facts position');
select throws_ok(format('select atum.company_project_reader_checkpoint_record_v41(%L,%L,%L,%L::jsonb)',
  current_setting('a.controller'),repeat('c',64),current_setting('a.executor'),
  (current_setting('a.record_input')::jsonb||jsonb_build_object('observedStreamPosition',99,
    'syncTokenDigest',repeat('e',64)))::text),
  'P0001','matrix_denied','a lower position cannot rewind a checkpoint');
select throws_ok(format('select atum.company_project_reader_checkpoint_record_v41(%L,%L,%L,%L::jsonb)',
  current_setting('a.controller'),repeat('c',64),current_setting('a.executor'),
  (current_setting('a.record_input')::jsonb||jsonb_build_object('factsStreamPosition',99,
    'syncTokenDigest',repeat('e',64)))::text),
  'P0001','matrix_invalid','a checkpoint cannot have facts behind the observed position');
update atum_private.company_project_reader_source_checkpoints set observed_at=clock_timestamp()-interval '4 minutes',
  valid_until=clock_timestamp()-interval '1 second'
  where company=current_setting('a.company')::uuid and project=current_setting('a.project')::uuid;
select is(atum.company_project_reader_checkpoint_read_v41(current_setting('a.controller')::uuid,
  repeat('c',64),current_setting('a.executor')::uuid,current_setting('a.checkpoint_input')::jsonb)->>'state',
  'unavailable','an expired checkpoint is withheld rather than reused');
select throws_ok(format('select atum.company_project_reader_checkpoint_read_v41(%L,%L,%L,%L::jsonb)',
  current_setting('a.controller'),repeat('c',64),current_setting('a.executor'),
  (current_setting('a.checkpoint_input')::jsonb||jsonb_build_object('sourceId',gen_random_uuid()))::text),
  'P0001','matrix_denied','another project source is refused');

-- Reminder work is claim-bound and carries the exact recipient identity facts.
update atum_private.company_board_reminder_occurrences set occurrence_at=clock_timestamp()-interval '1 minute'
  where company=current_setting('a.company')::uuid and card=current_setting('a.card')::uuid and kind='due';
select set_config('a.reminders',atum.company_board_reminders_v11(current_setting('a.controller')::uuid,
  repeat('c',64),null)::text,true);
select is(current_setting('a.reminders')::jsonb#>>'{items,0,claim,holderId}',
  current_setting('a.controller'),'reminder work presents a claim for the calling controller');
select ok(length(current_setting('a.reminders')::jsonb#>>'{items,0,claim,leaseToken}') between 32 and 512,
  'reminder work presents a lease token');
select is(current_setting('a.reminders')::jsonb#>>'{items,0,recipients,0,matrixUserId}',
  '@facts-member:facts-0329.invalid','member refs are mapped to their recorded Matrix user id');
select is(current_setting('a.reminders')::jsonb#>>'{items,0,recipients,0,preferenceSource}',
  'company_default','DND/mute facts are labelled as the declared company default');
select is(current_setting('a.reminders')::jsonb#>>'{items,0,timeZone}','Asia/Ho_Chi_Minh',
  'reminder work carries the card time zone');
select ok(not (atum.company_board_reminders(current_setting('a.controller')::uuid,repeat('c',64),null)
  ->'items'->0 ? 'claim'),'the frozen v1 reminder page still carries no claim');
select throws_ok(format('select atum.company_board_reminder_commit_v11(%L,%L,%L::jsonb)',
  current_setting('a.controller'),repeat('c',64),
  jsonb_build_object('schemaVersion',1,'occurrenceId',current_setting('a.reminders')::jsonb#>>'{items,0,occurrenceId}',
    'cardId',current_setting('a.card'),'cardRevision',2,'reminderKind','due',
    'claimGeneration',1,'claimHolderId',current_setting('a.controller'),'claimToken',repeat('f',64),
    'outcome','published','publishedEvent','$reminder:facts-0329.invalid')::text),
  'P0001','matrix_denied','a wrong claim token is refused');
select is(atum.company_board_reminder_commit_v11(current_setting('a.controller')::uuid,repeat('c',64),
  jsonb_build_object('schemaVersion',1,'occurrenceId',current_setting('a.reminders')::jsonb#>>'{items,0,occurrenceId}',
    'cardId',current_setting('a.card'),'cardRevision',2,'reminderKind','due',
    'claimGeneration',1,'claimHolderId',current_setting('a.controller'),
    'claimToken',current_setting('a.reminders')::jsonb#>>'{items,0,claim,leaseToken}',
    'outcome','published','publishedEvent','$reminder:facts-0329.invalid'))->>'recorded','true',
  'the exact claim commits one template publication');
select is(atum.company_board_reminder_commit_v11(current_setting('a.controller')::uuid,repeat('c',64),
  jsonb_build_object('schemaVersion',1,'occurrenceId',current_setting('a.reminders')::jsonb#>>'{items,0,occurrenceId}',
    'cardId',current_setting('a.card'),'cardRevision',2,'reminderKind','due',
    'claimGeneration',1,'claimHolderId',current_setting('a.controller'),
    'claimToken',current_setting('a.reminders')::jsonb#>>'{items,0,claim,leaseToken}',
    'outcome','published','publishedEvent','$reminder:facts-0329.invalid'))->>'recorded','true',
  'an exact committed replay stays idempotent');

-- B2: the platform has no per-member company mute/DND source. The frozen 1.1
-- contract requires the fields and the literal preferenceSource, so false is
-- the declared company default and is labelled as such, never an observation.
select is(current_setting('a.reminders')::jsonb#>>'{items,0,recipients,0,muted}','false',
  'mute is the declared company default, not an observed member preference');
select is(current_setting('a.reminders')::jsonb#>>'{items,0,recipients,0,dnd}','false',
  'DND is the declared company default, not an observed member preference');

-- S2: a source_thread reminder never carries an out-of-channel recipient. The
-- occurrence snapshot is kept while the card later becomes company-published,
-- which is the one shape 0326's current check cannot see (no publication channel).
select set_config('a.outsider',atum.matrix_resolve_principal('https://facts-0329.invalid','OUTSIDER')->>'principal',true);
select set_config('a.tmp',atum.company_workspace_command(current_setting('a.owner')::uuid,'invite',
  current_setting('a.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('a.outsider'),'role','member'))::text,true);
select set_config('a.invite',atum.company_workspace_command(current_setting('a.outsider')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select set_config('a.tmp',atum.company_workspace_command(current_setting('a.outsider')::uuid,'accept',
  current_setting('a.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('a.invite')))::text,true);
update atum_private.company_channel_admissions set state='revoking',revoke_reason='left'
  where company=current_setting('a.company')::uuid and channel=current_setting('a.general')::uuid
    and member=current_setting('a.outsider')::uuid;
select set_config('a.outsider_ref',atum_private.company_member_ref(current_setting('a.company')::uuid,
  current_setting('a.outsider')::uuid),true);
select set_config('a.event2','$accepted:facts-0329.invalid',true);
select set_config('a.verified2',jsonb_build_object('acceptanceKind','explicit_self','admissionGeneration',
  (select generation from atum_private.company_channel_admissions where company=current_setting('a.company')::uuid
    and channel=current_setting('a.general')::uuid and member=current_setting('a.member')::uuid),
  'agentPrincipal',current_setting('a.agent'),'at',to_char(clock_timestamp() at time zone 'UTC',
    'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'authorityGeneration',(select generation from atum_private.company_workspaces
      where principal=current_setting('a.company')::uuid),'channelGeneration',(select generation from atum_private.company_channels
      where company=current_setting('a.company')::uuid and id=current_setting('a.general')::uuid),
  'channelId',current_setting('a.general'),'companyId',current_setting('a.company'),
  'eventId',current_setting('a.event2'),'factsStreamPosition',100,'memberPrincipal',current_setting('a.member'),
  'memberRef',current_setting('a.member_ref'),'observedStreamPosition',100,'revisionEventId',null,
  'scopeDigest',repeat('d',64),'threadRootEventId','$root:facts-0329.invalid')::text,true);
select set_config('a.accepted',atum.company_board_evidence(current_setting('a.controller')::uuid,
  repeat('c',64),jsonb_build_object('schemaVersion',1,'operation','propose','requestId',gen_random_uuid(),
    'companyId',current_setting('a.company'),'channelId',current_setting('a.general'),
    'eventId',current_setting('a.event2'),'actionDigest',repeat('2',64),'cardId',null,
    'expectedCardRevision',null,'proposal',jsonb_build_object('title','Ship the launch','status','to_do',
      'projectId',current_setting('a.project'),'due',jsonb_build_object('kind','instant',
        'at',to_char((clock_timestamp()-interval '1 minute') at time zone 'UTC',
          'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'timeZone','Asia/Ho_Chi_Minh',
        'originalText','one minute ago'))),current_setting('a.verified2')::jsonb)::text,true);
select set_config('a.channel_card',current_setting('a.accepted')::jsonb#>>'{card,cardId}',true);
-- Evidence inserts the card before its owner row, so the reminder trigger saw no
-- recipients on that insert. One revision bump re-runs it with the owner present.
update atum_private.company_board_cards set revision=revision+1
  where company=current_setting('a.company')::uuid and id=current_setting('a.channel_card')::uuid;
select is((select count(*)::text from atum_private.company_board_reminder_occurrences
  where company=current_setting('a.company')::uuid and card=current_setting('a.channel_card')::uuid
    and kind='due'),'1','fixture: the channel card has one due occurrence');
update atum_private.company_board_cards set publication_kind='company',publication_channel=null,
  publication_admission_generation=null,publication_scope_digest=null,conversation_thread=null
  where company=current_setting('a.company')::uuid and id=current_setting('a.channel_card')::uuid;
update atum_private.company_board_reminder_occurrences
  set recipients=to_jsonb(array[current_setting('a.member_ref'),current_setting('a.outsider_ref')]::text[]),
    occurrence_at=clock_timestamp()-interval '1 minute'
  where company=current_setting('a.company')::uuid and card=current_setting('a.channel_card')::uuid
    and state='pending';
select is(jsonb_array_length(atum.company_board_reminders_v11(current_setting('a.controller')::uuid,
  repeat('c',64),null)->'items'),0,
  'an out-of-channel participant suppresses the whole source_thread reminder');
select is((select bool_and(state='suppressed') from atum_private.company_board_reminder_occurrences
  where company=current_setting('a.company')::uuid and card=current_setting('a.channel_card')::uuid),
  true,'the poisoned occurrence is suppressed, not emitted');

-- F1: the audience snapshot is re-checked at commit, not only when the claim is
-- listed. The occurrence keeps its source_thread target while the card is
-- company-published, so 0326's current check (no publication channel) passes
-- and only the captured channel audience can refuse the publication.
update atum_private.company_board_reminder_occurrences
  set state='pending',published_event=null,delivery_day=null,committed_at=null,
    claim_controller=null,claim_expires_at=null,claimed_at=null,claim_generation=0,
    recipients=to_jsonb(array[current_setting('a.member_ref')]::text[]),
    occurrence_at=clock_timestamp()-interval '1 minute'
  where company=current_setting('a.company')::uuid and card=current_setting('a.channel_card')::uuid
    and kind='due';
select set_config('a.drift',atum.company_board_reminders_v11(current_setting('a.controller')::uuid,
  repeat('c',64),null)::text,true);
select is(jsonb_array_length(current_setting('a.drift')::jsonb->'items'),1,
  'fixture: the restored occurrence is claimable while the member is in the channel audience');
update atum_private.company_channel_admissions set state='revoking',revoke_reason='left'
  where company=current_setting('a.company')::uuid and channel=current_setting('a.general')::uuid
    and member=current_setting('a.member')::uuid;
select throws_ok(format('select atum.company_board_reminder_commit_v11(%L,%L,%L::jsonb)',
  current_setting('a.controller'),repeat('c',64),
  jsonb_build_object('schemaVersion',1,'occurrenceId',current_setting('a.drift')::jsonb#>>'{items,0,occurrenceId}',
    'cardId',current_setting('a.channel_card'),
    'cardRevision',(select revision from atum_private.company_board_cards
      where company=current_setting('a.company')::uuid and id=current_setting('a.channel_card')::uuid),
    'reminderKind','due',
    'claimGeneration',(select claim_generation from atum_private.company_board_reminder_occurrences
      where id=(current_setting('a.drift')::jsonb#>>'{items,0,occurrenceId}')::uuid),
    'claimHolderId',current_setting('a.controller'),
    'claimToken',current_setting('a.drift')::jsonb#>>'{items,0,claim,leaseToken}',
    'outcome','published','publishedEvent','$drift:facts-0329.invalid')::text),
  'P0001','matrix_denied','a recipient removed from the channel audience between list and commit is refused');
select is(jsonb_array_length(atum.company_board_reminders_v11(current_setting('a.controller')::uuid,
  repeat('c',64),null)->'items'),0,
  'the audience-drifted occurrence is suppressed on the next list');
select is((select state||':'||coalesce(published_event,'') from atum_private.company_board_reminder_occurrences
  where company=current_setting('a.company')::uuid and card=current_setting('a.channel_card')::uuid
    and kind='due'),'suppressed:','no published fact is recorded for the refused commit');

select is((select count(*)::text from unnest(array[
  'atum.company_board_reminders(uuid,text,uuid)',
  'atum.company_board_reminder_commit(uuid,text,jsonb)',
  'atum.company_board_work(uuid,text,uuid,uuid)',
  'atum.company_board_evidence(uuid,text,jsonb,jsonb)'
]) f where to_regprocedure(f) is not null),'4','the frozen board surfaces stay installed');

select * from finish();
rollback;
