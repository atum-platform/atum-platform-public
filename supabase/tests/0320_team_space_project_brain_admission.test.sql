begin;
create extension if not exists pgtap with schema extensions;
select plan(17);

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_project_source_publications'::regclass,
  'atum_private.company_project_reader_file_grants_v12'::regclass)),
  'publication and exact v2 reader grants are private RLS state');
select is((select count(*)::text from unnest(array[
  'atum.company_project_reader_work_v4(uuid,text,uuid,uuid)',
  'atum.company_project_reader_receipt_commit_v4(uuid,text,uuid,jsonb)',
  'atum.company_project_reader_file_grant_v4(uuid,text,uuid,jsonb)'
]) f where has_function_privilege('service_role',f,'EXECUTE')),'3',
  'service role receives the three negotiated v4 reader entry points');
select ok(not has_table_privilege('service_role','atum_private.company_project_source_publications','SELECT')
  and not has_function_privilege('authenticated','atum.company_project_reader_work_v4(uuid,text,uuid,uuid)','EXECUTE'),
  'ambient roles cannot inspect publication state or call v4 reader work');
select ok(exists(select 1 from information_schema.columns where table_schema='atum_private'
  and table_name='company_project_sources' and column_name='file_v12')
  and exists(select 1 from information_schema.columns where table_schema='atum_private'
  and table_name='company_project_reader_receipts' and column_name='facts_stream_position'),
  '0320 carries exact v2 file identity and caught-up receipt positions');

select set_config('r.owner',atum.matrix_resolve_principal('https://repair-0320.invalid','OWNER')->>'principal',true);
select set_config('r.member',atum.matrix_resolve_principal('https://repair-0320.invalid','MEMBER')->>'principal',true);
select set_config('r.sibling',atum.matrix_resolve_principal('https://repair-0320.invalid','SIBLING')->>'principal',true);
select set_config('r.company',(atum.company_workspace_command(current_setting('r.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','0320 repair'))#>>'{company,id}'),true);
select set_config('r.project',(atum.company_workspace_command(current_setting('r.owner')::uuid,'create-project',
  current_setting('r.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Repair')))
  #>>'{projects,0,id}',true);
select set_config('r.public',atum.company_channel_command(current_setting('r.owner')::uuid,'create',
  current_setting('r.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
  'displayName','Project public','projectId',current_setting('r.project')))#>>'{channel,id}',true);

select set_config('r.tmp',atum.company_workspace_command(current_setting('r.owner')::uuid,'invite',
  current_setting('r.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('r.member'),'role','member'))::text,true);
select set_config('r.invite',atum.company_workspace_command(current_setting('r.member')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select set_config('r.tmp',atum.company_workspace_command(current_setting('r.member')::uuid,'accept',
  current_setting('r.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('r.invite')))::text,true);
select set_config('r.tmp',atum.company_workspace_command(current_setting('r.owner')::uuid,'project-member',
  current_setting('r.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'projectId',current_setting('r.project'),'memberPrincipal',current_setting('r.member'),'included',true))::text,true);

select set_config('r.tmp',atum.company_workspace_command(current_setting('r.owner')::uuid,'invite',
  current_setting('r.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('r.sibling'),'role','member'))::text,true);
select set_config('r.invite2',atum.company_workspace_command(current_setting('r.sibling')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select set_config('r.tmp',atum.company_workspace_command(current_setting('r.sibling')::uuid,'accept',
  current_setting('r.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('r.invite2')))::text,true);
select set_config('r.private',(atum.company_channel_command_v14(current_setting('r.owner')::uuid,
  current_setting('r.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'operation','create',
  'displayName','Private sibling','visibility','private'))#>>'{channelId}'),true);

select set_config('r.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('r.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('r.controller')::uuid,repeat('c',64));
select set_config('r.manager',atum.company_channel_manager_assign(current_setting('r.controller')::uuid,
  repeat('c',64),'https://repair-0320.invalid','REPAIRMANAGER','@repair-manager:matrix.invalid')::text,true);

select atum_private.company_channel_admit(current_setting('r.company')::uuid,
  current_setting('r.public')::uuid,current_setting('r.member')::uuid,'active');
update atum_private.company_channels set state='active' where company=current_setting('r.company')::uuid
  and id in (current_setting('r.public')::uuid,current_setting('r.private')::uuid);
update atum_private.company_channel_rooms room set create_attempted=true,
  room=case when room.channel=current_setting('r.public')::uuid then '!public:repair-0320.invalid'
    else '!private:repair-0320.invalid' end,room_digest=repeat('a',64),policy_witness=repeat('b',64),
  reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
  reconciled_manager_epoch=1,reconciled_channel_state='active',
  reconciled_members=atum_private.company_channel_expected_members(room.company,room.channel),
  reconciled_exclusions=atum_private.company_channel_expected_exclusions(room.company,room.channel)
  from atum_private.company_workspaces w,atum_private.company_channels ch
  where room.company=current_setting('r.company')::uuid and ch.company=room.company and ch.id=room.channel
    and w.principal=room.company
    and room.channel in (current_setting('r.public')::uuid,current_setting('r.private')::uuid);

select is(atum_private.company_project_reader_ready_room(current_setting('r.company')::uuid,
  current_setting('r.public')::uuid),'!public:repair-0320.invalid',
  'admission-scoped ready room ignores an active human admitted only to a private sibling');
select is(atum_private.company_project_reader_ready_room(current_setting('r.company')::uuid,
  current_setting('r.private')::uuid),'!private:repair-0320.invalid',
  'private sibling readiness uses its own expected members and exclusions');
select lives_ok(format('select atum_private.company_project_sources_seed(%L,%L)',
  current_setting('r.company'),current_setting('r.project')),
  'automatic bounded source enrollment runs after room readiness');
select set_config('r.source',(select id::text from atum_private.company_project_sources
  where company=current_setting('r.company')::uuid and project=current_setting('r.project')::uuid
    and kind='channel' and state='active'),true);
select is((select count(*)::text from atum_private.company_project_sources
  where company=current_setting('r.company')::uuid and project=current_setting('r.project')::uuid
    and kind='channel' and state='active'),'1','automatic enrollment creates one active channel source');
select ok(atum_private.company_project_source_current(current_setting('r.source')::uuid),
  'whole-project-compatible admitted source is current');

select set_config('r.reader_principal',gen_random_uuid()::text,true);
select set_config('r.reader',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('r.reader_principal')::uuid,'agent');
insert into atum_private.company_project_readers(company,project,executor,principal,controller,issuer,mas_user,
  matrix_user,assignment_state,session_state,trust)
values(current_setting('r.company')::uuid,current_setting('r.project')::uuid,current_setting('r.reader')::uuid,
  current_setting('r.reader_principal')::uuid,current_setting('r.controller')::uuid,
  'https://repair-0320.invalid','REPAIRREADER','@repair-reader:matrix.invalid','active','creating','pending');
insert into atum_private.company_project_reader_receipts(company,project,source,reader,kind,state,gap_code,
  authority_generation,source_generation,assignment_epoch,observed_at,input,source_epoch,publication_generation)
select current_setting('r.company')::uuid,current_setting('r.project')::uuid,s.id,current_setting('r.reader')::uuid,
  'channel','paused','receipt_pending',w.generation,ss.generation,1,clock_timestamp()-interval '6 minutes','{}',
  s.source_epoch,s.publication_generation
from atum_private.company_project_sources s
join atum_private.company_project_source_sets ss on ss.company=s.company and ss.project=s.project
join atum_private.company_workspaces w on w.principal=s.company where s.id=current_setting('r.source')::uuid;
select is(atum_private.company_project_reader_receipt_current(current_setting('r.reader')::uuid,
  current_setting('r.source')::uuid,(select generation from atum_private.company_workspaces
    where principal=current_setting('r.company')::uuid),(select generation from atum_private.company_project_source_sets
    where company=current_setting('r.company')::uuid and project=current_setting('r.project')::uuid),1),false,
  'legacy receipt older than five minutes is withheld');
update atum_private.company_project_reader_receipts set observed_at=clock_timestamp()
  where source=current_setting('r.source')::uuid;
select ok(atum_private.company_project_reader_receipt_current(current_setting('r.reader')::uuid,
  current_setting('r.source')::uuid,(select generation from atum_private.company_workspaces
    where principal=current_setting('r.company')::uuid),(select generation from atum_private.company_project_source_sets
    where company=current_setting('r.company')::uuid and project=current_setting('r.project')::uuid),1),
  'fresh legacy paused receipt remains current without fabricating live content');
select throws_ok(format('update atum_private.company_project_reader_receipts set schema_version=4,
  checkpoint_valid_until=clock_timestamp()+interval ''5 minutes'',observed_stream_position=10,
  facts_stream_position=9 where source=%L',current_setting('r.source')),
  '23514',null,'v4 channel receipt rejects membership facts behind the observed edit position');

update atum_private.company_channel_admissions set state='removed'
  where company=current_setting('r.company')::uuid and channel=current_setting('r.public')::uuid
    and member=current_setting('r.member')::uuid;
update atum_private.company_channels set generation=generation+1
  where company=current_setting('r.company')::uuid and id=current_setting('r.public')::uuid;
select atum_private.company_project_source_publication_refresh(current_setting('r.company')::uuid,
  current_setting('r.project')::uuid);
select is(atum_private.company_project_source_current(current_setting('r.source')::uuid),false,
  'project-member admission loss invalidates the source publication immediately');
select is(jsonb_array_length(atum.company_project_sources_read(current_setting('r.member')::uuid,
  current_setting('r.company')::uuid,current_setting('r.project')::uuid)->'sources'),0,
  'legacy source projection exposes no inaccessible title, pointer or retained count');
select is(atum.company_project_brief_read(current_setting('r.member')::uuid,
  current_setting('r.company')::uuid,current_setting('r.project')::uuid)->>'coverage','stale',
  'legacy brief route withholds prose after publication authority loss');
select ok(not (atum.company_project_brief_read(current_setting('r.member')::uuid,
  current_setting('r.company')::uuid,current_setting('r.project')::uuid) ? 'sections'),
  'legacy stale marker contains no former commitments or citations');
select is((select state from atum_private.company_project_source_publications
  where source=current_setting('r.source')::uuid),'revoked','revocation persists as publication evidence for restore');

select * from finish();
rollback;
