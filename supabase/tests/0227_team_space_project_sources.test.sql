begin;
create extension if not exists pgtap with schema extensions;
select plan(46);

select ok((select bool_and(relrowsecurity) from pg_class
  where oid in ('atum_private.company_project_source_sets'::regclass,
    'atum_private.company_project_sources'::regclass,
    'atum_private.company_project_source_requests'::regclass)),
  'all project-source state is private RLS state');
select is((select count(*)::text from unnest(array[
    'atum.company_project_sources_read(uuid,uuid,uuid)',
    'atum.company_project_sources_command(uuid,uuid,uuid,jsonb)'
  ]) f where has_function_privilege('service_role',f,'EXECUTE')),'2',
  'service role receives only the two project-source APIs');
select ok(not has_function_privilege('service_role',
    'atum_private.company_project_sources_document(uuid,uuid,uuid)','EXECUTE')
  and not has_function_privilege('authenticated',
    'atum.company_project_sources_read(uuid,uuid,uuid)','EXECUTE'),
  'private helpers and authenticated SQL roles grant no ambient capability');
select ok(not has_table_privilege('service_role','atum_private.company_project_sources','SELECT')
  and not has_table_privilege('authenticated','atum_private.company_project_source_requests','SELECT'),
  'no API role reads source or replay tables directly');

select set_config('cps.issuer','https://project-sources-tap.invalid/'||gen_random_uuid(),true);
select set_config('cps.owner_subject','owner'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('cps.member_subject','member'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('cps.nonproject_subject','nonproject'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('cps.outsider_subject','outsider'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('cps.owner',atum.matrix_resolve_principal(current_setting('cps.issuer'),current_setting('cps.owner_subject'))->>'principal',true);
select set_config('cps.member',atum.matrix_resolve_principal(current_setting('cps.issuer'),current_setting('cps.member_subject'))->>'principal',true);
select set_config('cps.nonproject',atum.matrix_resolve_principal(current_setting('cps.issuer'),current_setting('cps.nonproject_subject'))->>'principal',true);
select set_config('cps.outsider',atum.matrix_resolve_principal(current_setting('cps.issuer'),current_setting('cps.outsider_subject'))->>'principal',true);
select set_config('cps.company',(atum.company_workspace_command(current_setting('cps.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Project Sources TAP'))#>>'{company,id}'),true);

select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('cps.owner'),'invite',
  current_setting('cps.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('cps.member'),'role','member')::text),'owner invites project member');
select set_config('cps.member_invitation',atum.company_workspace_command(current_setting('cps.member')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('cps.member'),'accept',
  current_setting('cps.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('cps.member_invitation'))::text),'project member accepts');
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('cps.owner'),'invite',
  current_setting('cps.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('cps.nonproject'),'role','member')::text),'owner invites company-only member');
select set_config('cps.nonproject_invitation',atum.company_workspace_command(current_setting('cps.nonproject')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('cps.nonproject'),'accept',
  current_setting('cps.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('cps.nonproject_invitation'))::text),'company-only member accepts');

select set_config('cps.project',atum.company_workspace_command(current_setting('cps.owner')::uuid,'create-project',
  current_setting('cps.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Launch'))
  #>>'{projects,0,id}',true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('cps.owner'),'project-member',
  current_setting('cps.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'projectId',current_setting('cps.project'),'memberPrincipal',current_setting('cps.member'),'included',true)::text),
  'owner adds the second human to the project');

select set_config('cps.other_company',(atum.company_workspace_command(current_setting('cps.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Other Company'))#>>'{company,id}'),true);
select set_config('cps.other_project',atum.company_workspace_command(current_setting('cps.owner')::uuid,'create-project',
  current_setting('cps.other_company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Other Project'))
  #>>'{projects,0,id}',true);

select set_config('cps.channel',atum.company_channel_command(current_setting('cps.owner')::uuid,'create',
  current_setting('cps.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Launch',
  'projectId',current_setting('cps.project')))#>>'{channel,id}',true);
select set_config('cps.channel_two',atum.company_channel_command(current_setting('cps.owner')::uuid,'create',
  current_setting('cps.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Decisions',
  'projectId',current_setting('cps.project')))#>>'{channel,id}',true);
select set_config('cps.unlinked_channel',atum.company_channel_command(current_setting('cps.owner')::uuid,'create',
  current_setting('cps.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'displayName','General'))
  #>>'{channel,id}',true);

select set_config('cps.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('cps.controller')::uuid);
select set_config('cps.manager',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('cps.manager')::uuid,'agent');
insert into atum_private.company_channel_manager(
  principal,controller,issuer,mas_user,matrix_user,session_state,session_id,session_expires,trust
) values(current_setting('cps.manager')::uuid,current_setting('cps.controller')::uuid,current_setting('cps.issuer'),
  'PROJECTSOURCESMANAGER','@project-sources-manager:matrix.invalid','active','PROJECTSOURCESSESSION',
  clock_timestamp()+interval '1 hour','active');
update atum_private.company_channels set state='active'
  where company=current_setting('cps.company')::uuid;
update atum_private.company_channel_rooms r set create_attempted=true,
  room='!'||replace(r.channel::text,'-','')||':matrix.invalid',room_digest=repeat('a',64),policy_witness=repeat('b',64),
  reconciled_authority_generation=w.generation,reconciled_channel_generation=c.generation,
  reconciled_manager_epoch=1,reconciled_channel_state='active',
  reconciled_members=(select array_agg(m.member order by m.member) from atum_private.company_memberships m
    where m.company=r.company and m.state='active'),reconciled_exclusions='{}'
  from atum_private.company_workspaces w,atum_private.company_channels c
  where r.company=current_setting('cps.company')::uuid and w.principal=r.company
    and c.company=r.company and c.id=r.channel;

select set_config('cps.file_request',gen_random_uuid()::text,true);
insert into atum_private.company_drive_files(
  company,channel,uploader,request_id,request_hash,name,content_type,byte_size,sha256,state,
  resource,etag,room,event,matrix_transaction,published_at
) values(current_setting('cps.company')::uuid,current_setting('cps.channel')::uuid,
  current_setting('cps.owner')::uuid,current_setting('cps.file_request')::uuid,repeat('c',64),
  'brief.pdf','application/pdf',12,repeat('d',64),'published',
  jsonb_build_object('storage','storage','space','space','opaque','file'),'"etag"',
  '!'||replace(current_setting('cps.channel'),'-','')||':matrix.invalid','$project-file',
  'atum-cf-'||current_setting('cps.file_request'),clock_timestamp());
select set_config('cps.file',(select id::text from atum_private.company_drive_files
  where uploader=current_setting('cps.owner')::uuid
    and request_id=current_setting('cps.file_request')::uuid),true);

select throws_ok(format('select atum.company_project_sources_read(%L,%L,%L)',current_setting('cps.outsider'),
  current_setting('cps.company'),current_setting('cps.project')),'P0001','matrix_denied',
  'an outsider learns no project source metadata');
select throws_ok(format('select atum.company_project_sources_read(%L,%L,%L)',current_setting('cps.nonproject'),
  current_setting('cps.company'),current_setting('cps.project')),'P0001','matrix_denied',
  'a company-only member learns no project source metadata');
select is(atum.company_project_sources_read(current_setting('cps.member')::uuid,current_setting('cps.company')::uuid,
  current_setting('cps.project')::uuid)->>'sourceGeneration','0','project member reads the empty source generation');
select is(atum.company_project_sources_read(current_setting('cps.member')::uuid,current_setting('cps.company')::uuid,
  current_setting('cps.project')::uuid)#>>'{coverage,state}','empty','empty source set is explicit');
select is(jsonb_array_length(atum.company_project_sources_read(current_setting('cps.member')::uuid,
  current_setting('cps.company')::uuid,current_setting('cps.project')::uuid)->'eligibleChannels'),2,
  'only the two linked ready channels are eligible');
select is(jsonb_array_length(atum.company_project_sources_read(current_setting('cps.member')::uuid,
  current_setting('cps.company')::uuid,current_setting('cps.project')::uuid)->'eligibleFiles'),1,
  'one published immutable linked file is eligible');
select ok(not (atum.company_project_sources_read(current_setting('cps.member')::uuid,current_setting('cps.company')::uuid,
  current_setting('cps.project')::uuid)->'eligibleChannels') @> jsonb_build_array(jsonb_build_object(
    'channelId',current_setting('cps.unlinked_channel'))),'unlinked channels do not become project sources');
select throws_ok(format('select atum.company_project_sources_read(%L,%L,%L)',current_setting('cps.owner'),
  current_setting('cps.company'),current_setting('cps.other_project')),'P0001','matrix_denied',
  'a project from another company is not a cross-company capability');

select set_config('cps.include_channel_request',gen_random_uuid()::text,true);
select set_config('cps.include_channel',jsonb_build_object('requestId',current_setting('cps.include_channel_request')::uuid,
  'operation','include_channel','channelId',current_setting('cps.channel')::uuid,'expectedSourceGeneration',0)::text,true);
select throws_ok(format('select atum.company_project_sources_command(%L,%L,%L,%L)',current_setting('cps.member'),
  current_setting('cps.company'),current_setting('cps.project'),current_setting('cps.include_channel')),
  'P0001','matrix_denied','project members cannot mutate the admin-owned source set');
select throws_ok(format('select atum.company_project_sources_command(%L,%L,%L,%L)',current_setting('cps.owner'),
  current_setting('cps.company'),current_setting('cps.project'),
  (current_setting('cps.include_channel')::jsonb||'{"actor":"forged"}')::text),
  'P0001','matrix_invalid','client-supplied authority is invalid before mutation');
select throws_ok(format('select atum.company_project_sources_command(%L,%L,%L,%L)',current_setting('cps.owner'),
  current_setting('cps.company'),current_setting('cps.project'),
  (current_setting('cps.include_channel')::jsonb||'{"expectedSourceGeneration":1}')::text),
  'PT409','matrix_conflict','stale source generation cannot mutate');
select is(atum.company_project_sources_command(current_setting('cps.owner')::uuid,current_setting('cps.company')::uuid,
  current_setting('cps.project')::uuid,current_setting('cps.include_channel')::jsonb)#>>'{coverage,state}','pending',
  'including the linked ready channel creates pending coverage');
select is((select generation::text from atum_private.company_project_source_sets where
  company=current_setting('cps.company')::uuid and project=current_setting('cps.project')::uuid),'1',
  'first include advances one source generation');
select is((select count(*)::text from atum_private.company_project_sources where
  company=current_setting('cps.company')::uuid and project=current_setting('cps.project')::uuid),'1',
  'one selected source exists');
select is((select count(*)::text from atum_private.company_project_source_requests where
  actor=current_setting('cps.owner')::uuid and request=current_setting('cps.include_channel_request')::uuid),'1',
  'one accepted request receipt exists');
select is(jsonb_array_length(atum.company_project_sources_command(current_setting('cps.owner')::uuid,
  current_setting('cps.company')::uuid,current_setting('cps.project')::uuid,
  current_setting('cps.include_channel')::jsonb)->'sources'),1,'lost-response retry has one effect');
select is((select generation::text from atum_private.company_project_source_sets where
  company=current_setting('cps.company')::uuid and project=current_setting('cps.project')::uuid),'1',
  'exact request retry does not advance generation');
select throws_ok(format('select atum.company_project_sources_command(%L,%L,%L,%L)',current_setting('cps.owner'),
  current_setting('cps.company'),current_setting('cps.project'),
  (current_setting('cps.include_channel')::jsonb||jsonb_build_object('channelId',current_setting('cps.channel_two')))::text),
  'PT409','matrix_request_conflict','changed request UUID replay cannot redirect a source');
select throws_ok(format('select atum.company_project_sources_command(%L,%L,%L,%L)',current_setting('cps.owner'),
  current_setting('cps.company'),current_setting('cps.project'),jsonb_build_object('requestId',gen_random_uuid(),
  'operation','include_channel','channelId',current_setting('cps.channel_two'),'expectedSourceGeneration',1)::text),
  'PT409','matrix_conflict','only one channel source may be active');
select throws_ok(format('select atum.company_project_sources_command(%L,%L,%L,%L)',current_setting('cps.owner'),
  current_setting('cps.company'),current_setting('cps.project'),jsonb_build_object('requestId',gen_random_uuid(),
  'operation','include_channel','channelId',current_setting('cps.unlinked_channel'),'expectedSourceGeneration',1)::text),
  'P0001','matrix_denied','unlinked channel identity is denied');

select set_config('cps.include_file_request',gen_random_uuid()::text,true);
select set_config('cps.include_file',jsonb_build_object('requestId',current_setting('cps.include_file_request')::uuid,
  'operation','include_file','fileId',current_setting('cps.file')::uuid,'revision',1,'expectedSourceGeneration',1)::text,true);
select is(atum.company_project_sources_command(current_setting('cps.owner')::uuid,current_setting('cps.company')::uuid,
  current_setting('cps.project')::uuid,current_setting('cps.include_file')::jsonb)->>'sourceGeneration','2',
  'published linked file advances the source generation');
select is(atum.company_project_sources_read(current_setting('cps.member')::uuid,current_setting('cps.company')::uuid,
  current_setting('cps.project')::uuid)#>>'{sources,1,file,file_id}',current_setting('cps.file'),
  'file source projection pins the immutable file identity');
select is((select count(*)::text from atum_private.company_project_sources where
  company=current_setting('cps.company')::uuid and project=current_setting('cps.project')::uuid and state='active'),'2',
  'one channel and one file source are active');
select throws_ok(format('select atum.company_project_sources_command(%L,%L,%L,%L)',current_setting('cps.owner'),
  current_setting('cps.company'),current_setting('cps.project'),jsonb_build_object('requestId',gen_random_uuid(),
  'operation','include_file','fileId',current_setting('cps.file'),'revision',2,'expectedSourceGeneration',2)::text),
  'P0001','matrix_invalid','only immutable revision one is accepted');

select set_config('cps.channel_source',(select id::text from atum_private.company_project_sources where
  company=current_setting('cps.company')::uuid and project=current_setting('cps.project')::uuid and kind='channel'),true);
select throws_ok(format('select atum.company_project_sources_command(%L,%L,%L,%L)',current_setting('cps.owner'),
  current_setting('cps.company'),current_setting('cps.project'),jsonb_build_object('requestId',gen_random_uuid(),
  'operation','withdraw','sourceId',gen_random_uuid(),'expectedSourceGeneration',2)::text),
  'P0001','matrix_denied','forged source identity is denied');
select set_config('cps.withdraw_channel_request',gen_random_uuid()::text,true);
select set_config('cps.withdraw_channel',jsonb_build_object('requestId',current_setting('cps.withdraw_channel_request')::uuid,
  'operation','withdraw','sourceId',current_setting('cps.channel_source')::uuid,'expectedSourceGeneration',2)::text,true);
select is(atum.company_project_sources_command(current_setting('cps.owner')::uuid,current_setting('cps.company')::uuid,
  current_setting('cps.project')::uuid,current_setting('cps.withdraw_channel')::jsonb)->>'sourceGeneration','3',
  'withdrawal advances generation');
select ok((select state='withdrawn' and withdrawn_by=current_setting('cps.owner')::uuid and withdrawn_at is not null
  from atum_private.company_project_sources where id=current_setting('cps.channel_source')::uuid),
  'withdrawal retains tombstone attribution');
select is(atum.company_project_sources_read(current_setting('cps.member')::uuid,current_setting('cps.company')::uuid,
  current_setting('cps.project')::uuid)#>>'{coverage,state}','pending','remaining file keeps coverage pending');
select is(atum.company_project_sources_command(current_setting('cps.owner')::uuid,current_setting('cps.company')::uuid,
  current_setting('cps.project')::uuid,current_setting('cps.withdraw_channel')::jsonb)->>'sourceGeneration','3',
  'exact withdrawal retry is one effect');
select throws_ok(format('select atum.company_project_sources_command(%L,%L,%L,%L)',current_setting('cps.owner'),
  current_setting('cps.company'),current_setting('cps.project'),jsonb_build_object('requestId',gen_random_uuid(),
  'operation','include_channel','channelId',current_setting('cps.channel'),'expectedSourceGeneration',3)::text),
  'PT409','matrix_conflict','withdrawn channel identity cannot resurrect');
select is(atum.company_project_sources_command(current_setting('cps.owner')::uuid,current_setting('cps.company')::uuid,
  current_setting('cps.project')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'operation','include_channel',
  'channelId',current_setting('cps.channel_two')::uuid,'expectedSourceGeneration',3))->>'sourceGeneration','4',
  'another eligible channel may replace a withdrawn source');

select set_config('cps.file_source',(select id::text from atum_private.company_project_sources where
  company=current_setting('cps.company')::uuid and project=current_setting('cps.project')::uuid
  and kind='company_file' and state='active'),true);
select is(atum.company_project_sources_command(current_setting('cps.owner')::uuid,current_setting('cps.company')::uuid,
  current_setting('cps.project')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'operation','withdraw',
  'sourceId',current_setting('cps.file_source')::uuid,'expectedSourceGeneration',4))->>'sourceGeneration','5',
  'file withdrawal advances generation without deleting lineage');
select set_config('cps.channel_two_source',(select id::text from atum_private.company_project_sources where
  company=current_setting('cps.company')::uuid and project=current_setting('cps.project')::uuid
  and kind='channel' and state='active'),true);
select is(atum.company_project_sources_command(current_setting('cps.owner')::uuid,current_setting('cps.company')::uuid,
  current_setting('cps.project')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'operation','withdraw',
  'sourceId',current_setting('cps.channel_two_source')::uuid,'expectedSourceGeneration',5))#>>'{coverage,state}','empty',
  'withdrawing every active source produces explicit empty coverage');
select is((select count(*)::text from atum_private.company_project_sources where
  company=current_setting('cps.company')::uuid and project=current_setting('cps.project')::uuid),'3',
  'all three source identities survive as durable lineage');
select throws_ok(format('select atum.company_project_sources_command(%L,%L,%L,%L)',current_setting('cps.owner'),
  current_setting('cps.company'),current_setting('cps.project'),jsonb_build_object('requestId',gen_random_uuid(),
  'operation','include_file','fileId',current_setting('cps.file'),'revision',1,'expectedSourceGeneration',6)::text),
  'PT409','matrix_conflict','withdrawn file identity cannot resurrect');

select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('cps.owner'),'project-member',
  current_setting('cps.company'),jsonb_build_object('requestId',gen_random_uuid(),'projectId',current_setting('cps.project'),
  'memberPrincipal',current_setting('cps.member'),'included',false)::text),'project member is removed');
select throws_ok(format('select atum.company_project_sources_read(%L,%L,%L)',current_setting('cps.member'),
  current_setting('cps.company'),current_setting('cps.project')),'P0001','matrix_denied',
  'project removal denies the next source read');

select * from finish();
rollback;
