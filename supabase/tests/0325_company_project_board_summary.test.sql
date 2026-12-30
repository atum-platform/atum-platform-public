begin;
create extension if not exists pgtap with schema extensions;
select plan(14);

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_project_summary_sets_v4'::regclass,
  'atum_private.company_project_summary_versions_v4'::regclass,
  'atum_private.company_project_summary_corrections_v4'::regclass,
  'atum_private.company_project_summary_requests_v4'::regclass)),
  'v4 summary versions, corrections and requests are private RLS state');
select is((select count(*)::text from unnest(array[
  'atum.company_project_summary_commit_v4(uuid,text,uuid,jsonb)',
  'atum.company_project_brain_read_v4(uuid,uuid,uuid)',
  'atum.company_project_brief_correct_v4(uuid,uuid,uuid,jsonb)',
  'atum.company_project_task_open_v4(uuid,uuid,uuid,uuid)'
]) f where has_function_privilege('service_role',f,'EXECUTE')),'4',
  'service role receives only four project-brain v4 entry points');
select ok(not has_table_privilege('service_role','atum_private.company_project_summary_versions_v4','SELECT')
  and not has_function_privilege('authenticated','atum.company_project_brain_read_v4(uuid,uuid,uuid)','EXECUTE'),
  'ambient roles cannot inspect or invoke project brain v4');

select set_config('s.owner',atum.matrix_resolve_principal('https://summary-0325.invalid','OWNER')->>'principal',true);
select set_config('s.member',atum.matrix_resolve_principal('https://summary-0325.invalid','MEMBER')->>'principal',true);
select set_config('s.company',(atum.company_workspace_command(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Summary Company'))#>>'{company,id}'),true);
select set_config('s.project',(atum.company_workspace_command(current_setting('s.owner')::uuid,'create-project',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Release B')))
  #>>'{projects,0,id}',true);
select set_config('s.public',atum.company_channel_command(current_setting('s.owner')::uuid,'create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
  'displayName','Release public','projectId',current_setting('s.project')))#>>'{channel,id}',true);
select set_config('s.tmp',atum.company_workspace_command(current_setting('s.owner')::uuid,'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('s.member'),'role','member'))::text,true);
select set_config('s.invite',atum.company_workspace_command(current_setting('s.member')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select set_config('s.tmp',atum.company_workspace_command(current_setting('s.member')::uuid,'accept',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('s.invite')))::text,true);
select set_config('s.tmp',atum.company_workspace_command(current_setting('s.owner')::uuid,'project-member',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'projectId',current_setting('s.project'),'memberPrincipal',current_setting('s.member'),'included',true))::text,true);
select set_config('s.private',(atum.company_channel_command_v14(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'operation','create',
  'displayName','Restricted project sibling','visibility','private'))#>>'{channelId}'),true);
select atum_private.company_channel_admit(current_setting('s.company')::uuid,
  current_setting('s.public')::uuid,current_setting('s.member')::uuid,'active');

select set_config('s.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('s.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
values(current_setting('s.controller')::uuid,repeat('c',64));
select set_config('s.manager',atum.company_channel_manager_assign(current_setting('s.controller')::uuid,
  repeat('c',64),'https://summary-0325.invalid','SUMMARYMANAGER','@summary-manager:matrix.invalid')::text,true);
update atum_private.company_channels set state='active' where company=current_setting('s.company')::uuid
  and id in (current_setting('s.public')::uuid,current_setting('s.private')::uuid);
update atum_private.company_channel_rooms room set create_attempted=true,
  room=case when room.channel=current_setting('s.public')::uuid then '!public:summary-0325.invalid'
    else '!private:summary-0325.invalid' end,room_digest=repeat('a',64),policy_witness=repeat('b',64),
  reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
  reconciled_manager_epoch=1,reconciled_channel_state='active',
  reconciled_members=atum_private.company_channel_expected_members(room.company,room.channel),
  reconciled_exclusions=atum_private.company_channel_expected_exclusions(room.company,room.channel)
  from atum_private.company_workspaces w,atum_private.company_channels ch
  where room.company=current_setting('s.company')::uuid and ch.company=room.company and ch.id=room.channel
    and w.principal=room.company
    and room.channel in (current_setting('s.public')::uuid,current_setting('s.private')::uuid);
select atum_private.company_project_sources_seed(current_setting('s.company')::uuid,current_setting('s.project')::uuid);
select set_config('s.source',(select id::text from atum_private.company_project_sources
  where company=current_setting('s.company')::uuid and project=current_setting('s.project')::uuid
    and kind='channel' and state='active'),true);

select is(atum.company_project_brain_read_v4(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid,current_setting('s.project')::uuid)#>>'{coverage,state}','pending',
  'project brain starts as a body-free pending marker');
select ok(not (atum.company_project_brain_read_v4(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid,current_setting('s.project')::uuid) ? 'brief'),
  'pending marker contains no task names, prose or hidden counts');

select set_config('s.card',gen_random_uuid()::text,true);
select set_config('s.tmp',atum.company_board_command(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','create','cardId',current_setting('s.card'),
    'title','Send launch draft','projectId',current_setting('s.project')))::text,true);
select set_config('s.agent',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('s.agent')::uuid,'agent');
insert into atum_private.company_board_cards(company,board,id,display_key,title,status,project,publication_kind,
  field_provenance,origin,created_actor,updated_actor)
select current_setting('s.company')::uuid,b.id,gen_random_uuid(),'tsk_SUGGESTED1','Review supplier terms','suggested',
  current_setting('s.project')::uuid,'company',jsonb_build_object('title','{}','description',null,'owners','{}',
  'due','{}','status','{}','projectTag','{}'),'cos',current_setting('s.agent')::uuid,current_setting('s.agent')::uuid
from atum_private.company_boards b where b.company=current_setting('s.company')::uuid;
insert into atum_private.company_board_cards(company,board,id,display_key,title,status,project,publication_kind,
  publication_channel,publication_admission_generation,publication_scope_digest,conversation_thread,
  field_provenance,origin,created_actor,updated_actor)
select current_setting('s.company')::uuid,b.id,gen_random_uuid(),'tsk_HIDDEN001','Restricted hidden task','suggested',
  current_setting('s.project')::uuid,'channel',current_setting('s.private')::uuid,1,repeat('e',64),
  '$hidden:summary.invalid',jsonb_build_object('title','{}','description',null,'owners','{}','due','{}',
  'status','{}','projectTag','{}'),'cos',current_setting('s.agent')::uuid,current_setting('s.agent')::uuid
from atum_private.company_boards b where b.company=current_setting('s.company')::uuid;
select set_config('s.snapshot',atum_private.company_project_board_snapshot_v4(current_setting('s.company')::uuid,
  current_setting('s.project')::uuid)::text,true);
select is(jsonb_array_length(current_setting('s.snapshot')::jsonb->'acceptedTasks'),1,
  'board summary has one accepted task from board authority');
select is(jsonb_array_length(current_setting('s.snapshot')::jsonb->'suggestedTasks'),1,
  'Suggested stays a separate proposal and hidden restricted task is absent');
select ok(position('Restricted hidden task' in current_setting('s.snapshot'))=0,
  'restricted task title and count do not leak into broader project summary input');

select set_config('s.reader_principal',gen_random_uuid()::text,true);
select set_config('s.reader',gen_random_uuid()::text,true);
select set_config('s.holder',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('s.reader_principal')::uuid,'agent');
insert into atum_private.company_project_readers(company,project,executor,principal,controller,issuer,mas_user,
  matrix_user,assignment_state,session_state,session_id,session_expires,trust,lease_holder,lease_token,
  lease_generation,lease_acquired,lease_expires)
values(current_setting('s.company')::uuid,current_setting('s.project')::uuid,current_setting('s.reader')::uuid,
  current_setting('s.reader_principal')::uuid,current_setting('s.controller')::uuid,'https://summary-0325.invalid',
  'SUMMARYREADER','@summary-reader:matrix.invalid','active','active','SUMMARYSESSION',clock_timestamp()+interval '1 hour',
  'active',current_setting('s.holder')::uuid,repeat('L',64),1,clock_timestamp(),clock_timestamp()+interval '30 minutes');
insert into atum_private.company_project_reader_custody(reader,assignment_epoch,generation,sealed)
values(current_setting('s.reader')::uuid,1,1,repeat('S',64));
insert into atum_private.company_project_reader_memberships(reader,company,project,source,channel,desired,
  reconciled_desired,reconciled_authority_generation,reconciled_channel_generation,reconciled_source_generation,
  reconciled_assignment_epoch,reconciled_room,policy_witness)
select current_setting('s.reader')::uuid,s.company,s.project,s.id,s.channel,true,true,w.generation,ch.generation,
  ss.generation,1,'!public:summary-0325.invalid',repeat('f',64)
from atum_private.company_project_sources s join atum_private.company_workspaces w on w.principal=s.company
join atum_private.company_channels ch on ch.company=s.company and ch.id=s.channel
join atum_private.company_project_source_sets ss on ss.company=s.company and ss.project=s.project
where s.id=current_setting('s.source')::uuid;
insert into atum_private.company_project_reader_receipts(company,project,source,reader,kind,state,
  authority_generation,source_generation,assignment_epoch,room,through_event,policy_witness,observed_at,input,
  schema_version,source_epoch,publication_generation,checkpoint_valid_until,observed_stream_position,facts_stream_position)
select s.company,s.project,s.id,current_setting('s.reader')::uuid,'channel','live',w.generation,ss.generation,1,
  '!public:summary-0325.invalid','$summary:matrix.invalid',repeat('f',64),clock_timestamp(),'{}',4,
  s.source_epoch,s.publication_generation,clock_timestamp()+interval '5 minutes',100,100
from atum_private.company_project_sources s join atum_private.company_workspaces w on w.principal=s.company
join atum_private.company_project_source_sets ss on ss.company=s.company and ss.project=s.project
where s.id=current_setting('s.source')::uuid;

select set_config('s.decision',repeat('d',64),true);
select set_config('s.evidence_digest',encode(extensions.digest(convert_to(jsonb_build_object(
  'goal',jsonb_build_object('displayName','Release B','text',null,'citation',null),
  'decisions',jsonb_build_array(jsonb_build_object('itemId',current_setting('s.decision'),
    'excerpt','Release B uses one master board.','citation',jsonb_build_object('kind','channel',
      'sourceId',current_setting('s.source'),'channelId',current_setting('s.public'),
      'eventId','$decision:summary.invalid','at',to_char(clock_timestamp() at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"')),
    'assertion','source')),'openQuestions','[]'::jsonb,'fileNotes','[]'::jsonb)::text,'UTF8'),'sha256'),'hex'),true);
insert into atum_private.company_project_summary_versions_v4(company,project,version,reader,authority_generation,
  source_generation,publication_generation,board_revision,projection_revision,assignment_epoch,
  card_revision_digest,evidence_digest,as_of,input)
select current_setting('s.company')::uuid,current_setting('s.project')::uuid,1,current_setting('s.reader')::uuid,
  w.generation,ss.generation,(select max(publication_generation) from atum_private.company_project_sources
    where company=w.principal and project=current_setting('s.project')::uuid),
  (current_setting('s.snapshot')::jsonb->>'boardRevision')::bigint,
  (current_setting('s.snapshot')::jsonb->>'projectionRevision')::bigint,1,
  current_setting('s.snapshot')::jsonb->>'cardRevisionDigest',current_setting('s.evidence_digest'),clock_timestamp(),
  jsonb_build_object('goal',jsonb_build_object('displayName','Release B','text',null,'citation',null),
    'acceptedTasks',current_setting('s.snapshot')::jsonb->'acceptedTasks',
    'suggestedTasks',current_setting('s.snapshot')::jsonb->'suggestedTasks',
    'decisions',jsonb_build_array(jsonb_build_object('itemId',current_setting('s.decision'),
      'excerpt','Release B uses one master board.','citation',jsonb_build_object('kind','channel',
        'sourceId',current_setting('s.source'),'channelId',current_setting('s.public'),
        'eventId','$decision:summary.invalid','at',to_char(clock_timestamp() at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"')),
      'assertion','source')),'openQuestions','[]'::jsonb,'fileNotes','[]'::jsonb,'gaps','[]'::jsonb)
from atum_private.company_workspaces w join atum_private.company_project_source_sets ss
  on ss.company=w.principal and ss.project=current_setting('s.project')::uuid
where w.principal=current_setting('s.company')::uuid;
update atum_private.company_project_summary_sets_v4 set current_version=1
  where company=current_setting('s.company')::uuid and project=current_setting('s.project')::uuid;

select is(atum.company_project_brain_read_v4(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  current_setting('s.project')::uuid)#>>'{coverage,state}','live','fresh receipts plus exact board vector publish v4 live');
select is(atum.company_project_brain_read_v4(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  current_setting('s.project')::uuid)#>>'{brief,tasks,accepted,0,cardId}',current_setting('s.card'),
  'live brief task is an exact board card revision reference');
select throws_ok(format('select atum.company_project_brief_correct_v4(%L,%L,%L,%L)',current_setting('s.owner'),
  current_setting('s.company'),current_setting('s.project'),jsonb_build_object('schemaVersion',4,
    'requestId',gen_random_uuid(),'expectedBriefVersion',1,'expectedBoardRevision',
    current_setting('s.snapshot')::jsonb->'boardRevision','expectedSourceGeneration',
    (select generation from atum_private.company_project_source_sets where company=current_setting('s.company')::uuid
      and project=current_setting('s.project')::uuid),'targetKind','task','targetItemId',current_setting('s.decision'),
    'text','not allowed')::text),'P0001','matrix_invalid','task correction cannot create a parallel commitment ledger');
select is(atum.company_project_brief_correct_v4(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  current_setting('s.project')::uuid,jsonb_build_object('schemaVersion',4,'requestId',gen_random_uuid(),
    'expectedBriefVersion',1,'expectedBoardRevision',current_setting('s.snapshot')::jsonb->'boardRevision',
    'expectedSourceGeneration',(select generation from atum_private.company_project_source_sets
      where company=current_setting('s.company')::uuid and project=current_setting('s.project')::uuid),
    'targetKind','decision','targetItemId',current_setting('s.decision'),'text','Board and cited summary.'))
  #>>'{brief,version}','2','decision correction appends a new immutable summary version');

select set_config('s.tmp',atum.company_board_command(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','patch','cardId',current_setting('s.card'),
    'expectedCardRevision',1,'patch',jsonb_build_object('title','Updated launch draft')))::text,true);
select is(atum.company_project_brain_read_v4(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  current_setting('s.project')::uuid)#>>'{coverage,state}','stale','board revision change invalidates prior summary');
select ok(not (atum.company_project_brain_read_v4(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid,current_setting('s.project')::uuid) ? 'brief'),
  'stale project brain withholds prior task names, decisions and hidden counts');

select * from finish();
rollback;
