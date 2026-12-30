begin;
create extension if not exists pgtap with schema extensions;
select plan(37);

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_board_requests_v11'::regclass,
  'atum_private.company_board_evidence_v11_requests'::regclass,
  'atum_private.company_board_notification_occurrences'::regclass)),
  'all 1.1 request and notification state stays private RLS state');
select is((select count(*)::text from unnest(array[
  'atum.company_board_card_read_v11(uuid,uuid,uuid)',
  'atum.company_board_list_v11(uuid,uuid,jsonb)',
  'atum.company_board_search_v11(uuid,uuid,jsonb)',
  'atum.company_board_command_v11(uuid,uuid,jsonb)',
  'atum.company_board_evidence_v11(uuid,text,jsonb,jsonb)',
  'atum.company_board_activity_v11(uuid,uuid,jsonb)',
  'atum.company_board_notifications_v11(uuid,text,uuid)',
  'atum.company_board_notification_commit_v11(uuid,text,jsonb)'
]) f where has_function_privilege('service_role',f,'EXECUTE')),'8',
  'service role receives exactly the eight negotiated 1.1 entry points');
select ok(not has_table_privilege('service_role','atum_private.company_board_notification_occurrences','SELECT')
  and not has_function_privilege('authenticated','atum.company_board_search_v11(uuid,uuid,jsonb)','EXECUTE'),
  'notification facts and 1.1 RPCs have no ambient access');
select ok(to_regprocedure('atum.company_board_list(uuid,uuid,jsonb)') is not null
  and to_regprocedure('atum.company_board_card_read(uuid,uuid,uuid)') is not null
  and to_regprocedure('atum.company_board_command(uuid,uuid,jsonb)') is not null,
  'the frozen /1 board entry points remain installed');

select set_config('v.owner',atum.matrix_resolve_principal('https://board-0351.invalid','OWNER')->>'principal',true);
select set_config('v.member',atum.matrix_resolve_principal('https://board-0351.invalid','MEMBER')->>'principal',true);
select set_config('v.company',(atum.company_workspace_command(current_setting('v.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Board 1.1 Company'))#>>'{company,id}'),true);
select set_config('v.tmp',atum.company_workspace_command(current_setting('v.owner')::uuid,'invite',
  current_setting('v.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('v.member'),'role','member'))::text,true);
select set_config('v.invite',atum.company_workspace_command(current_setting('v.member')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select set_config('v.tmp',atum.company_workspace_command(current_setting('v.member')::uuid,'accept',
  current_setting('v.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('v.invite')))::text,true);
select set_config('v.owner_ref',atum_private.company_member_ref(current_setting('v.company')::uuid,
  current_setting('v.owner')::uuid),true);
select set_config('v.member_ref',atum_private.company_member_ref(current_setting('v.company')::uuid,
  current_setting('v.member')::uuid),true);
insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user) values
  (current_setting('v.owner')::uuid,'https://board-0351.invalid','OWNER','@owner:board-0351.invalid'),
  (current_setting('v.member')::uuid,'https://board-0351.invalid','MEMBER','@member:board-0351.invalid');
insert into atum_private.aliases(handle,state,principal,generation,policy_version)
  values('mai','assigned',current_setting('v.member')::uuid,1,
    (select max(version) from atum_private.alias_policy_versions));
select set_config('v.channel',(select id::text from atum_private.company_channels
  where company=current_setting('v.company')::uuid and system_key='default'),true);

select set_config('v.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('v.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('v.controller')::uuid,repeat('c',64));
do $cos_binding$ declare
  company_value uuid:=current_setting('v.company')::uuid;
  controller_value uuid:=current_setting('v.controller')::uuid;
  agent_value uuid;executor_value uuid;device_value text;
begin
  select j.agent,j.executor,j.device into agent_value,executor_value,device_value
    from atum_private.company_ai_identity_jobs j where j.company=company_value;
  if not found then
    agent_value:=gen_random_uuid();
    insert into atum.principals(id,kind) values(agent_value,'agent');
    insert into atum_private.company_ai_identity_jobs(company,agent,username)
      values(company_value,agent_value,'agent-'||substr(repeat('a1b2c3d4e5',2),1,20))
      returning executor,device into executor_value,device_value;
  end if;
  if not exists(select 1 from atum.matrix_agents where principal=agent_value) then
    insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
      values(company_value,agent_value,'https://board-0351.invalid','BOARDCOS0351',
        '@board-cos:board-0351.invalid');
  end if;
  if not exists(select 1 from atum.matrix_executors where id=executor_value) then
    insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,kind)
      values(executor_value,company_value,device_value,gen_random_uuid(),'active',agent_value,'company_ai');
  end if;
  insert into atum_private.company_ai_agents(company,agent,executor,enabled,revision,state,assignment_epoch)
    values(company_value,agent_value,executor_value,true,1,'ready',3)
    on conflict(company) do update set enabled=true,state='ready',assignment_epoch=3;
  update atum_private.company_ai_identity_jobs set controller=controller_value where company=company_value;
  perform set_config('v.agent',agent_value::text,true);
end $cos_binding$;

select set_config('v.cos_result',atum.company_board_evidence_v11(current_setting('v.controller')::uuid,
  repeat('c',64),jsonb_build_object('schemaVersion',1,'operation','propose','requestId',gen_random_uuid(),
    'companyId',current_setting('v.company'),'channelId',current_setting('v.channel'),
    'eventId','$cos-proposal:board-0351.invalid','actionDigest',repeat('e',64),
    'cardId',null,'expectedCardRevision',null,'proposal',jsonb_build_object(
      'title','CoS launch proposal','priority','high','checklist',jsonb_build_array(jsonb_build_object(
        'itemId',gen_random_uuid(),'text','Confirm CoS evidence','order',0)))),
  jsonb_build_object('acceptanceKind','explicit_self','admissionGeneration',
      (select generation from atum_private.company_channel_admissions where company=current_setting('v.company')::uuid
        and channel=current_setting('v.channel')::uuid and member=current_setting('v.owner')::uuid),
    'agentPrincipal',current_setting('v.agent'),'at','2026-10-29T02:00:00Z',
    'authorityGeneration',(select generation from atum_private.company_workspaces
      where principal=current_setting('v.company')::uuid),
    'channelGeneration',(select generation from atum_private.company_channels
      where company=current_setting('v.company')::uuid and id=current_setting('v.channel')::uuid),
    'channelId',current_setting('v.channel'),'companyId',current_setting('v.company'),
    'eventId','$cos-proposal:board-0351.invalid','factsStreamPosition',1,
    'memberPrincipal',current_setting('v.owner'),'memberRef',current_setting('v.owner_ref'),
    'observedStreamPosition',1,'revisionEventId',null,'scopeDigest',repeat('d',64),
    'threadRootEventId','$cos-root:board-0351.invalid'))::text,true);
select is(atum.company_board_card_read_v11(current_setting('v.owner')::uuid,current_setting('v.company')::uuid,
  (current_setting('v.cos_result')::jsonb#>>'{card,cardId}')::uuid)->>'priority','high',
  'verified CoS evidence may propose the fixed priority through the 1.1 authority');
select is(jsonb_array_length(atum.company_board_card_read_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,(current_setting('v.cos_result')::jsonb#>>'{card,cardId}')::uuid)->'checklist'),1,
  'verified CoS evidence may propose an ordered incomplete checklist');

select set_config('v.card',gen_random_uuid()::text,true);
select set_config('v.create_request',gen_random_uuid()::text,true);
select set_config('v.create_result',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,
    'requestId',current_setting('v.create_request'),'operation','create','cardId',current_setting('v.card'),
    'title','Launch draft for @mai','description','Review launch draft',
    'priority','high','checklist',jsonb_build_array(jsonb_build_object(
      'itemId',gen_random_uuid(),'text','Confirm launch audience','order',0))))::text,true);
select is(current_setting('v.create_result')::jsonb#>>'{card,priority}','high',
  '1.1 create persists the closed priority enum');
select is(jsonb_array_length(current_setting('v.create_result')::jsonb#>'{card,checklist}'),1,
  '1.1 create persists a stable ordered checklist');
select is(current_setting('v.create_result')::jsonb#>>'{card,status}','to_do',
  'checking work never changes the frozen accepted-card status');
select ok(not (atum.company_board_card_read(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,current_setting('v.card')::uuid) ?| array[
    'priority','checklist','attachments','extensionProvenance']),
  '/1 card serialization remains byte-shaped without 1.1 fields');

select set_config('v.item',current_setting('v.create_result')::jsonb#>>'{card,checklist,0,itemId}',true);
select set_config('v.check_result',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','checklist','cardId',current_setting('v.card'),'expectedCardRevision',2,
    'mutation',jsonb_build_object('action','update','itemId',current_setting('v.item'),
      'patch',jsonb_build_object('done',true))))::text,true);
select ok((current_setting('v.check_result')::jsonb#>>'{card,checklist,0,done}')::boolean
  and current_setting('v.check_result')::jsonb#>>'{card,checklist,0,completedBy,memberRef}'
    =current_setting('v.owner_ref')
  and current_setting('v.check_result')::jsonb#>>'{card,checklist,0,completedAt}' is not null,
  'checklist completion actor and time are server-owned and paired');
select is(current_setting('v.check_result')::jsonb#>>'{card,status}','to_do',
  'checking the last item does not auto-complete the card');
select throws_ok(format('select atum.company_board_command_v11(%L,%L,%L)',current_setting('v.owner'),
  current_setting('v.company'),jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','checklist','cardId',current_setting('v.card'),'expectedCardRevision',3,
    'mutation',jsonb_build_object('action','add','item',jsonb_build_object(
      'itemId',gen_random_uuid(),'text',repeat('x',241),'order',1)))::text),
  'P0001','matrix_invalid','checklist text bound fails closed in SQL');
select throws_ok(format('select atum.company_board_command_v11(%L,%L,%L)',current_setting('v.owner'),
  current_setting('v.company'),jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','checklist','cardId',current_setting('v.card'),'expectedCardRevision',3,
    'mutation',jsonb_build_object('action','add','item',jsonb_build_object(
      'itemId',gen_random_uuid(),'text','Too far down','order',50)))::text),
  'P0001','matrix_invalid','checklist order bound fails closed in SQL');
select ok(not atum_private.company_board_checklist_valid_v11((select jsonb_agg(jsonb_build_object(
    'itemId',gen_random_uuid(),'text','Bounded item','done',false,'order',ordinal-1,
    'completedBy',null,'completedAt',null) order by ordinal) from generate_series(1,51) ordinal)),
  'stored checklists reject more than fifty items');
select throws_ok(format('select atum.company_board_list_v11(%L,%L,%L)',current_setting('v.owner'),
  current_setting('v.company'),jsonb_build_object('schemaVersion',1,'cursor',null,'projectId',null,
    'ownerMemberRef',null,'due','all','includeArchived',false,'priority',null,'limit',101)::text),
  'P0001','matrix_invalid','board list page bound fails closed in SQL');
select throws_ok(format('select atum.company_board_activity_v11(%L,%L,%L)',current_setting('v.owner'),
  current_setting('v.company'),jsonb_build_object('schemaVersion',1,'cardId',current_setting('v.card'),
    'cursor',null,'limit',101)::text),'P0001','matrix_invalid',
  'activity page bound fails closed in SQL');

select set_config('v.page_card',gen_random_uuid()::text,true);
select set_config('v.tmp',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','create','cardId',current_setting('v.page_card'),'title','Another launch draft',
    'description','Second launch draft','priority','high'))::text,true);
select set_config('v.search',atum.company_board_search_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'query','launch draft',
    'cursor',null,'limit',1,'fields',jsonb_build_array('title','description','checklist_text'),
    'projectId',null,'ownerMemberRef',null,'due','all','priority','high','includeArchived',false))::text,true);
select is(jsonb_array_length(current_setting('v.search')::jsonb->'results'),1,
  'indexed search returns the authorized high-priority match');
select set_config('v.search2',atum.company_board_search_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'query','launch draft',
    'cursor',current_setting('v.search')::jsonb->>'nextCursor','limit',1,
    'fields',jsonb_build_array('title','description','checklist_text'),'projectId',null,
    'ownerMemberRef',null,'due','all','priority','high','includeArchived',false))::text,true);
select ok(current_setting('v.search')::jsonb->>'nextCursor' is not null
  and jsonb_array_length(current_setting('v.search2')::jsonb->'results')=1
  and current_setting('v.search2')::jsonb->>'nextCursor' is null,
  'opaque search cursor pages authorized matches without duplication');
select ok(current_setting('v.search')::jsonb#>'{results,0,matchedFields}' @> '"title"'::jsonb
  and not (current_setting('v.search')::jsonb#>'{results,0}' ?| array['snippet','count','total']),
  'search returns match fields without snippets or hidden counts');
select throws_ok(format('select atum.company_board_search_v11(%L,%L,%L)',current_setting('v.owner'),
  current_setting('v.company'),jsonb_build_object('schemaVersion',1,'query','launch',
    'cursor',null,'limit',51,'fields',jsonb_build_array('title','description','checklist_text'),
    'projectId',null,'ownerMemberRef',null,'due','all','priority',null,'includeArchived',false)::text),
  'P0001','matrix_invalid','search page bound fails closed in SQL');
select throws_ok(format('select atum.company_board_command_v11(%L,%L,%L)',current_setting('v.owner'),
  current_setting('v.company'),jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','patch','cardId',current_setting('v.card'),'expectedCardRevision',3,
    'patch',jsonb_build_object('priority','critical'))::text),
  'P0001','matrix_invalid','priority enum drift fails closed in SQL');

select set_config('v.private',(atum.company_channel_command_v14(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'operation','create',
    'displayName','Restricted','visibility','private'))#>>'{channelId}'),true);
insert into atum_private.company_board_cards(company,board,id,display_key,title,description,status,
  publication_kind,publication_channel,publication_admission_generation,publication_scope_digest,
  conversation_thread,field_provenance,origin,created_actor,initiating_member,updated_actor)
select current_setting('v.company')::uuid,b.id,gen_random_uuid(),'tsk_SECRET351','Secret permission launch',
  'Hidden search text','suggested','channel',current_setting('v.private')::uuid,1,repeat('a',64),
  '$secret:board-0351.invalid',jsonb_build_object('title',p,'description',p,'owners',p,'due',p,
    'status',p,'projectTag',null),'cos',current_setting('v.agent')::uuid,
  current_setting('v.owner')::uuid,current_setting('v.agent')::uuid
from atum_private.company_boards b cross join lateral (select atum_private.company_board_provenance(
  current_setting('v.company')::uuid,current_setting('v.agent')::uuid,'cos',gen_random_uuid(),clock_timestamp()) p) provenance
where b.company=current_setting('v.company')::uuid;
select is(jsonb_array_length(atum.company_board_search_v11(current_setting('v.member')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'query','secret permission',
    'cursor',null,'limit',1,'fields',jsonb_build_array('title','description','checklist_text'),
    'projectId',null,'ownerMemberRef',null,'due','all','priority',null,'includeArchived',false))->'results'),0,
  'permission filtering happens before search pagination and reveals no restricted match');
select is(jsonb_array_length(atum.company_board_search_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'query','secret permission',
    'cursor',null,'limit',1,'fields',jsonb_build_array('title','description','checklist_text'),
    'projectId',null,'ownerMemberRef',null,'due','all','priority',null,'includeArchived',false))->'results'),1,
  'the admitted private-channel owner can search the same card');

select set_config('v.stale_revision',(select revision::text from atum_private.company_board_cards
  where company=current_setting('v.company')::uuid and id=current_setting('v.card')::uuid),true);
select set_config('v.tmp',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','patch','cardId',current_setting('v.card'),'expectedCardRevision',current_setting('v.stale_revision')::bigint,
    'patch',jsonb_build_object('priority','urgent')))::text,true);
select set_config('v.stale',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','patch','cardId',current_setting('v.card'),'expectedCardRevision',current_setting('v.stale_revision')::bigint,
    'patch',jsonb_build_object('priority','low')))::text,true);
select ok(current_setting('v.stale')::jsonb->>'state'='conflict'
  and current_setting('v.stale')::jsonb->>'reason'='stale_card_revision'
  and current_setting('v.stale')::jsonb#>>'{currentCard,priority}'='urgent',
  'stale mutations return the current authorized 1.1 card');

select set_config('v.undo_card',gen_random_uuid()::text,true);
select set_config('v.tmp',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','create','cardId',current_setting('v.undo_card'),'title','Undo base','description','First'))::text,true);
select set_config('v.patch',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','patch','cardId',current_setting('v.undo_card'),'expectedCardRevision',2,
    'patch',jsonb_build_object('title','Undo target','description','Second')))::text,true);
select set_config('v.tmp',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','patch','cardId',current_setting('v.undo_card'),'expectedCardRevision',3,
    'patch',jsonb_build_object('title','Later title')))::text,true);
select set_config('v.undo',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','undo','cardId',current_setting('v.undo_card'),'expectedCardRevision',4,
    'targetEventId',current_setting('v.patch')::jsonb->>'eventId'))::text,true);
select ok(current_setting('v.undo')::jsonb#>>'{card,title}'='Later title'
  and current_setting('v.undo')::jsonb#>>'{card,description}'='First',
  'precise Undo reverts only target fields that still match');
select set_config('v.priority_patch',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','patch','cardId',current_setting('v.undo_card'),'expectedCardRevision',5,
    'patch',jsonb_build_object('priority','high')))::text,true);
select set_config('v.tmp',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','patch','cardId',current_setting('v.undo_card'),'expectedCardRevision',6,
    'patch',jsonb_build_object('priority','urgent')))::text,true);
select set_config('v.undo_conflict',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','undo','cardId',current_setting('v.undo_card'),'expectedCardRevision',7,
    'targetEventId',current_setting('v.priority_patch')::jsonb->>'eventId'))::text,true);
select ok(current_setting('v.undo_conflict')::jsonb->>'state'='conflict'
  and current_setting('v.undo_conflict')::jsonb#>>'{currentCard,priority}'='urgent',
  'a fully superseded Undo conflicts with the current authorized card');
select set_config('v.activity1',atum.company_board_activity_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,
    'cardId',current_setting('v.undo_card'),'cursor',null,'limit',1))::text,true);
select set_config('v.activity2',atum.company_board_activity_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,
    'cardId',current_setting('v.undo_card'),'cursor',current_setting('v.activity1')::jsonb->>'nextCursor',
    'limit',1))::text,true);
select ok(current_setting('v.activity1')::jsonb->>'nextCursor' is not null
  and jsonb_array_length(current_setting('v.activity1')::jsonb->'events')=1
  and jsonb_array_length(current_setting('v.activity2')::jsonb->'events')=1
  and current_setting('v.activity1')::jsonb#>'{events,0,changes}' is not null
  and current_setting('v.activity1')::jsonb#>>'{events,0,actor,kind}'='human',
  'paged activity exposes cited field changes, actor and an opaque cursor');

select set_config('v.file_id',gen_random_uuid()::text,true);
insert into atum_private.company_drive_files_v12(id,company,audience_kind,audience_target,channel_visibility,
  uploader,uploader_epoch,reserve_request,reserve_hash,name,content_type,byte_size,sha256,
  audience_generation,state,resource,etag,ready_at)
select current_setting('v.file_id')::uuid,current_setting('v.company')::uuid,'channel',
  current_setting('v.private')::uuid,'private',current_setting('v.owner')::uuid,m.admission_epoch,
  gen_random_uuid(),repeat('a',64),'launch-plan.pdf','application/pdf',4096,repeat('b',64),
  ch.generation,'ready',jsonb_build_object('storage','drive','space','company','opaque','launch-plan'),
  'etag-351',clock_timestamp()
from atum_private.company_memberships m join atum_private.company_channels ch
  on ch.company=m.company and ch.id=current_setting('v.private')::uuid
where m.company=current_setting('v.company')::uuid and m.member=current_setting('v.owner')::uuid;
select set_config('v.file',(select atum_private.company_drive_file_ref_v12(f)::text
  from atum_private.company_drive_files_v12 f where f.id=current_setting('v.file_id')::uuid),true);
select set_config('v.attach',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','attachment','cardId',current_setting('v.card'),
    'expectedCardRevision',(select revision from atum_private.company_board_cards
      where company=current_setting('v.company')::uuid and id=current_setting('v.card')::uuid),
    'mutation',jsonb_build_object('action','add','file',current_setting('v.file')::jsonb)))::text,true);
select is(jsonb_array_length(current_setting('v.attach')::jsonb#>'{card,attachments}'),1,
  'card attachments persist an exact protected Company Drive reference');
select ok(not atum_private.company_board_attachments_valid_v11((select jsonb_agg(jsonb_build_object(
    'attachmentId',gen_random_uuid(),'file',jsonb_build_object('v',2,
      'company_id',current_setting('v.company'),'audience',jsonb_build_object('kind','channel',
        'channel_id',current_setting('v.private'),'visibility','private'),'file_id',gen_random_uuid(),
      'revision',1,'name','bounded.pdf','content_type','application/pdf','size',1,'sha256',repeat('a',64)),
    'addedBy',jsonb_build_object('kind','human','memberRef',current_setting('v.owner_ref')),
    'addedAt','2026-10-29T02:00:00Z')) from generate_series(1,21))),
  'stored attachments reject more than twenty protected file references');
select throws_ok(format('select atum.company_drive_file_download_grant_v12(%L,%L)',current_setting('v.member'),
  jsonb_build_object('requestId',gen_random_uuid(),'file',current_setting('v.file')::jsonb,
    'viewerAdmissionEpoch',(select admission_epoch from atum_private.company_memberships
      where company=current_setting('v.company')::uuid and member=current_setting('v.member')::uuid),
    'audienceGeneration',(select generation from atum_private.company_channels
      where company=current_setting('v.company')::uuid and id=current_setting('v.private')::uuid))::text),
  '42501','audience_revoked','opening an attachment revalidates current Company Drive audience');

select set_config('v.assign_request',gen_random_uuid()::text,true);
select set_config('v.assign_input',jsonb_build_object('schemaVersion',1,'requestId',current_setting('v.assign_request'),
  'operation','patch','cardId',current_setting('v.card'),
  'expectedCardRevision',(select revision from atum_private.company_board_cards
    where company=current_setting('v.company')::uuid and id=current_setting('v.card')::uuid),
  'patch',jsonb_build_object('owners',jsonb_build_array(current_setting('v.member_ref')),
    'primaryOwner',current_setting('v.member_ref'),'participants','[]'::jsonb))::text,true);
select set_config('v.tmp',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,current_setting('v.assign_input')::jsonb)::text,true);
select is((select count(*)::text from atum_private.company_board_notification_occurrences
  where company=current_setting('v.company')::uuid and card=current_setting('v.card')::uuid
    and trigger->>'kind' in ('assignment','material_change')),'2',
  'assignment and owner material-change attention enqueue once per member and trigger');
select set_config('v.tmp',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,current_setting('v.assign_input')::jsonb)::text,true);
select is((select count(*)::text from atum_private.company_board_notification_occurrences
  where company=current_setting('v.company')::uuid and card=current_setting('v.card')::uuid
    and trigger->>'kind' in ('assignment','material_change')),'2',
  'exact command replay creates no duplicate notification occurrence');
select set_config('v.tmp',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','patch','cardId',current_setting('v.card'),
    'expectedCardRevision',(select revision from atum_private.company_board_cards
      where company=current_setting('v.company')::uuid and id=current_setting('v.card')::uuid),
    'patch',jsonb_build_object('due',jsonb_build_object('kind','date','date','2026-10-30',
      'timeZone','Asia/Ho_Chi_Minh','originalText','tomorrow'),'status','in_progress')))::text,true);
select is((select trigger->'fields' from atum_private.company_board_notification_occurrences
  where event=(current_setting('v.tmp')::jsonb->>'eventId')::uuid and recipient=current_setting('v.member')::uuid
    and trigger->>'kind'='material_change'),jsonb_build_array('due','status'),
  'due and status material changes enqueue one deduplicated per-member attention event');
select set_config('v.tmp',atum.company_board_command_v11(current_setting('v.owner')::uuid,
  current_setting('v.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','patch','cardId',current_setting('v.card'),
    'expectedCardRevision',(select revision from atum_private.company_board_cards
      where company=current_setting('v.company')::uuid and id=current_setting('v.card')::uuid),
    'patch',jsonb_build_object('title','Ask @mai to review')))::text,true);
select is((select count(*)::text from atum_private.company_board_notification_occurrences
  where company=current_setting('v.company')::uuid and card=current_setting('v.card')::uuid
    and event=(current_setting('v.tmp')::jsonb->>'eventId')::uuid
    and trigger->>'kind'='mention'),'1','direct @mention text enqueues one member attention event');
select set_config('v.work',atum.company_board_notifications_v11(current_setting('v.controller')::uuid,
  repeat('c',64),null)::text,true);
select ok(jsonb_array_length(current_setting('v.work')::jsonb->'items')>=1
  and current_setting('v.work')::jsonb#>>'{items,0,target,kind}'='board_attention'
  and current_setting('v.work')::jsonb#>>'{items,0,recipient,preferenceSource}'='company_default'
  and not (current_setting('v.work')::jsonb#>'{items,0,recipient,muted}')::boolean
  and not (current_setting('v.work')::jsonb#>'{items,0,recipient,dnd}')::boolean,
  'attention reuses claimed reminder delivery facts and never invents a CoS DM target');
select is(atum.company_board_notification_commit_v11(current_setting('v.controller')::uuid,repeat('c',64),
  jsonb_build_object('schemaVersion',1,'occurrenceId',current_setting('v.work')::jsonb#>>'{items,0,occurrenceId}',
    'cardId',current_setting('v.work')::jsonb#>>'{items,0,cardId}',
    'cardRevision',(current_setting('v.work')::jsonb#>>'{items,0,cardRevision}')::bigint,
    'eventId',current_setting('v.work')::jsonb#>>'{items,0,eventId}',
    'recipientMemberRef',current_setting('v.work')::jsonb#>>'{items,0,recipient,memberRef}',
    'claimGeneration',1,'claimHolderId',current_setting('v.controller'),
    'claimToken',current_setting('v.work')::jsonb#>>'{items,0,claim,leaseToken}',
    'outcome','published','publishedEvent','$attention:board-0351.invalid'))->>'recorded','true',
  'claim-fenced attention commit records the existing outbox publication result');

select * from finish();
rollback;
