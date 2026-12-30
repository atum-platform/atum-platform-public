begin;
create extension if not exists pgtap with schema extensions;
select plan(85);

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_project_readers'::regclass,
  'atum_private.company_project_reader_custody'::regclass,
  'atum_private.company_project_reader_memberships'::regclass,
  'atum_private.company_project_reader_receipts'::regclass,
  'atum_private.company_project_reader_file_grants'::regclass)),
  'reader assignment, custody, membership, receipts and file grants are private RLS state');
select is((select count(*)::text from unnest(array[
  'atum.company_project_reader_assign(uuid,text,uuid,uuid,text,text,text)',
  'atum.company_project_reader_controller(uuid,text,uuid,jsonb)',
  'atum.company_project_reader_work(uuid,text,uuid,uuid)',
  'atum.company_project_reader_status_read(uuid,uuid,uuid)',
  'atum.company_project_reader_membership_work(uuid,text,uuid,uuid)',
  'atum.company_project_reader_channel_members(uuid,text,uuid,uuid)',
  'atum.company_project_reader_membership_reconciled(uuid,text,jsonb)',
  'atum.company_project_reader_receipt_commit(uuid,text,uuid,jsonb)',
  'atum.company_project_reader_file_grant(uuid,text,uuid,jsonb,text)'
]) f where has_function_privilege('service_role',f,'EXECUTE')),'9',
  'service role receives only the nine project-reader entry points');
select ok(not has_function_privilege('service_role',
    'atum_private.company_project_reader_status_document(uuid,uuid,uuid)','EXECUTE')
  and not has_function_privilege('authenticated',
    'atum.company_project_reader_status_read(uuid,uuid,uuid)','EXECUTE'),
  'private helpers and authenticated SQL roles gain no ambient reader capability');
select ok(not has_table_privilege('service_role','atum_private.company_project_reader_receipts','SELECT')
  and not has_table_privilege('authenticated','atum_private.company_project_readers','SELECT'),
  'API roles cannot read reader tables directly');
select is((select count(*)::text from information_schema.columns
  where table_schema='atum_private' and table_name='company_project_reader_receipts'
    and column_name in ('message_body','file_bytes')),'0',
  'receipt state has no message-body or protected-file-byte column');

select set_config('tpr.issuer','https://project-reader-tap.invalid/'||gen_random_uuid(),true);
select set_config('tpr.owner_subject','owner'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('tpr.member_subject','member'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('tpr.outsider_subject','outsider'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('tpr.owner',atum.matrix_resolve_principal(current_setting('tpr.issuer'),current_setting('tpr.owner_subject'))->>'principal',true);
select set_config('tpr.member',atum.matrix_resolve_principal(current_setting('tpr.issuer'),current_setting('tpr.member_subject'))->>'principal',true);
select set_config('tpr.outsider',atum.matrix_resolve_principal(current_setting('tpr.issuer'),current_setting('tpr.outsider_subject'))->>'principal',true);
select set_config('tpr.company',(atum.company_workspace_command(current_setting('tpr.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Project Reader TAP'))#>>'{company,id}'),true);
select set_config('tpr.tmp',atum.company_workspace_command(current_setting('tpr.owner')::uuid,'invite',
  current_setting('tpr.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('tpr.member'),'role','member'))::text,true);
select set_config('tpr.invitation',atum.company_workspace_command(current_setting('tpr.member')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select set_config('tpr.tmp',atum.company_workspace_command(current_setting('tpr.member')::uuid,'accept',
  current_setting('tpr.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('tpr.invitation')))::text,true);
select set_config('tpr.project',atum.company_workspace_command(current_setting('tpr.owner')::uuid,'create-project',
  current_setting('tpr.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Launch'))
  #>>'{projects,0,id}',true);
select set_config('tpr.tmp',atum.company_workspace_command(current_setting('tpr.owner')::uuid,'project-member',
  current_setting('tpr.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'projectId',current_setting('tpr.project'),'memberPrincipal',current_setting('tpr.member'),'included',true))::text,true);
select set_config('tpr.channel',atum.company_channel_command(current_setting('tpr.owner')::uuid,'create',
  current_setting('tpr.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
  'displayName','Launch','projectId',current_setting('tpr.project')))#>>'{channel,id}',true);

select set_config('tpr.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('tpr.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('tpr.controller')::uuid,repeat('c',64));
select set_config('tpr.manager',atum.company_channel_manager_assign(current_setting('tpr.controller')::uuid,
  repeat('c',64),current_setting('tpr.issuer'),'PROJECTREADERMANAGER',
  '@project-reader-manager:matrix.invalid')::text,true);
select set_config('tpr.manager_executor',current_setting('tpr.manager')::jsonb->>'executorId',true);
select set_config('tpr.manager_holder',gen_random_uuid()::text,true);
select set_config('tpr.manager_lease',atum.company_channel_manager_controller(
  current_setting('tpr.controller')::uuid,repeat('c',64),current_setting('tpr.manager_executor')::uuid,
  jsonb_build_object('operation','lease-acquire','holderId',current_setting('tpr.manager_holder')::uuid,
    'assignmentEpoch',1))::text,true);
select set_config('tpr.manager_token',current_setting('tpr.manager_lease')::jsonb->>'leaseToken',true);

update atum_private.company_channels set state='active'
  where company=current_setting('tpr.company')::uuid and id=current_setting('tpr.channel')::uuid;
update atum_private.company_channel_rooms room set create_attempted=true,
  room='!project-reader:matrix.invalid',room_digest=repeat('a',64),policy_witness=repeat('b',64),
  reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
  reconciled_manager_epoch=1,reconciled_channel_state='active',
  reconciled_members=(select array_agg(m.member order by m.member)
    from atum_private.company_memberships m where m.company=room.company and m.state='active'),
  reconciled_exclusions='{}'
  from atum_private.company_workspaces w,atum_private.company_channels ch
  where room.company=current_setting('tpr.company')::uuid and room.channel=current_setting('tpr.channel')::uuid
    and w.principal=room.company and ch.company=room.company and ch.id=room.channel;

select set_config('tpr.file_request',gen_random_uuid()::text,true);
insert into atum_private.company_drive_spaces(
  company,state,desired_generation,reconciled_generation,space_id,root_resource,quota_bytes,reconciled_members
) values(current_setting('tpr.company')::uuid,'active',1,1,'storage$project-reader',
  jsonb_build_object('storage','storage','space','space','opaque','root'),33554432,
  (select array_agg(m.member order by m.member) from atum_private.company_memberships m
    where m.company=current_setting('tpr.company')::uuid and m.state='active'));
insert into atum_private.company_drive_files(
  company,channel,uploader,request_id,request_hash,name,content_type,byte_size,sha256,state,
  resource,etag,room,event,matrix_transaction,published_at
) values(current_setting('tpr.company')::uuid,current_setting('tpr.channel')::uuid,
  current_setting('tpr.owner')::uuid,current_setting('tpr.file_request')::uuid,repeat('d',64),
  'plan.pdf','application/pdf',2048,repeat('e',64),'published',
  jsonb_build_object('storage','storage','space','space','opaque','plan'),'"etag"',
  '!project-reader:matrix.invalid','$file:matrix.invalid','atum-cf-'||current_setting('tpr.file_request'),
  clock_timestamp());
select set_config('tpr.file',(select id::text from atum_private.company_drive_files
  where request_id=current_setting('tpr.file_request')::uuid),true);

select set_config('tpr.tmp',atum.company_project_sources_command(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','include_channel',
    'channelId',current_setting('tpr.channel')::uuid,'expectedSourceGeneration',0))::text,true);
select set_config('tpr.channel_source',(select id::text from atum_private.company_project_sources
  where company=current_setting('tpr.company')::uuid and project=current_setting('tpr.project')::uuid
    and kind='channel' and state='active'),true);

select throws_ok(format('select atum.company_project_reader_status_read(%L,%L,%L)',
  current_setting('tpr.outsider'),current_setting('tpr.company'),current_setting('tpr.project')),
  'P0001','matrix_denied','outsider learns no reader coverage metadata');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{coverage,state}',
  'pending','an enrolled source remains pending before reader assignment');
select throws_ok(format('select atum.company_project_reader_assign(%L,%L,%L,%L,%L,%L,%L)',
  current_setting('tpr.controller'),repeat('x',64),current_setting('tpr.company'),current_setting('tpr.project'),
  current_setting('tpr.issuer'),'PROJECTREADER','@project-reader:matrix.invalid'),
  'P0001','matrix_denied','reader assignment requires the current controller digest');

select set_config('tpr.assignment',atum.company_project_reader_assign(current_setting('tpr.controller')::uuid,
  repeat('c',64),current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid,
  current_setting('tpr.issuer'),'PROJECTREADER','@project-reader:matrix.invalid')::text,true);
select is(current_setting('tpr.assignment')::jsonb->>'schemaVersion','2','reader assignment is versioned');
select is(current_setting('tpr.assignment')::jsonb->>'assignmentEpoch','1','first reader assignment starts epoch one');
select set_config('tpr.reader',current_setting('tpr.assignment')::jsonb->>'executorId',true);
select set_config('tpr.reader_principal',current_setting('tpr.assignment')::jsonb->>'readerPrincipal',true);
select throws_ok(format('select atum.company_project_reader_assign(%L,%L,%L,%L,%L,%L,%L)',
  current_setting('tpr.controller'),repeat('c',64),current_setting('tpr.company'),current_setting('tpr.project'),
  current_setting('tpr.issuer'),'OTHERREADER','@other-reader:matrix.invalid'),
  'PT409','matrix_request_conflict','one project binding cannot be redirected to another reader identity');
select is(atum.company_project_reader_controller(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,'{"operation":"plan"}')#>>'{reader,role}',
  'shared_project_source_reader','reader exposes the dedicated project-source role');
select is(atum.company_project_reader_controller(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,'{"operation":"plan"}')#>>'{reader,capabilityProfile}',
  'team_space_project_sources_only','reader exposes no manager or generic-agent capability');
select is(jsonb_array_length(atum.company_project_reader_work(current_setting('tpr.controller')::uuid,
  repeat('c',64),null,null)->'readers'),1,'assigned project appears once in bounded reader work');
select is(atum.company_project_reader_work(current_setting('tpr.controller')::uuid,repeat('c',64),null,null)
  #>>'{readers,0,sources,0,membershipState}','pending','channel work waits for manager membership acknowledgement');

select set_config('tpr.reader_holder',gen_random_uuid()::text,true);
select set_config('tpr.reader_lease',atum.company_project_reader_controller(current_setting('tpr.controller')::uuid,
  repeat('c',64),current_setting('tpr.reader')::uuid,jsonb_build_object('operation','lease-acquire',
  'holderId',current_setting('tpr.reader_holder')::uuid,'assignmentEpoch',1))::text,true);
select is(current_setting('tpr.reader_lease')::jsonb->>'held','true','one project-reader process obtains the lease');
select set_config('tpr.reader_token',current_setting('tpr.reader_lease')::jsonb->>'leaseToken',true);
select is(atum.company_project_reader_controller(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,jsonb_build_object('operation','lease-acquire','holderId',gen_random_uuid(),
  'assignmentEpoch',1))->>'held','false','a competing process cannot share the live reader lease');
select throws_ok(format('select atum.company_project_reader_controller(%L,%L,%L,%L)',
  current_setting('tpr.controller'),repeat('c',64),current_setting('tpr.reader'),
  jsonb_build_object('operation','custody-get','holderId',current_setting('tpr.reader_holder')::uuid,
  'leaseToken',repeat('x',64),'assignmentEpoch',1,'storeGeneration',1)::text),
  'P0001','matrix_denied','fabricated lease token cannot read reader custody');
select throws_ok(format('select atum.company_project_reader_receipt_commit(%L,%L,%L,%L)',
  current_setting('tpr.controller'),repeat('c',64),current_setting('tpr.reader'),jsonb_build_object(
  'schemaVersion',2,'operation','commit','companyId',current_setting('tpr.company'),
  'projectId',current_setting('tpr.project'),'sourceId',current_setting('tpr.channel_source'),'kind','channel',
  'authorityGeneration',(select generation from atum_private.company_workspaces where principal=current_setting('tpr.company')::uuid),
  'sourceGeneration',1,'assignmentEpoch',1,'holderId',current_setting('tpr.reader_holder')::uuid,
  'leaseToken',current_setting('tpr.reader_token'),'state','live','observedAt',clock_timestamp(),
  'roomId','!project-reader:matrix.invalid','throughEventId','$before-bootstrap:matrix.invalid',
  'policyWitness',repeat('f',64))::text),
  'P0001','matrix_denied','held lease alone cannot publish live before session trust and custody');

select set_config('tpr.session_begin',atum.company_project_reader_controller(current_setting('tpr.controller')::uuid,
  repeat('c',64),current_setting('tpr.reader')::uuid,jsonb_build_object('operation','session-begin','action','create',
  'holderId',current_setting('tpr.reader_holder')::uuid,'leaseToken',current_setting('tpr.reader_token'),
  'assignmentEpoch',1,'storeGeneration',1))::text,true);
select is(current_setting('tpr.session_begin')::jsonb->>'providerAllowed','true',
  'exactly one external reader session create is authorized');
select set_config('tpr.session_operation',current_setting('tpr.session_begin')::jsonb->>'sessionOperationId',true);
select set_config('tpr.session_expires',(clock_timestamp()+interval '30 minutes')::text,true);
select lives_ok(format('select atum.company_project_reader_controller(%L,%L,%L,%L)',
  current_setting('tpr.controller'),repeat('c',64),current_setting('tpr.reader'),
  jsonb_build_object('operation','session-commit','operationId',current_setting('tpr.session_operation'),
  'sessionId','PROJECTREADERSESSION','expiresAt',current_setting('tpr.session_expires'),
  'holderId',current_setting('tpr.reader_holder')::uuid,'leaseToken',current_setting('tpr.reader_token'),
  'assignmentEpoch',1,'storeGeneration',1)::text),'reader session commits under the exact operation and lease');
select set_config('tpr.custody',atum.company_project_reader_controller(current_setting('tpr.controller')::uuid,
  repeat('c',64),current_setting('tpr.reader')::uuid,jsonb_build_object('operation','custody-put',
  'holderId',current_setting('tpr.reader_holder')::uuid,'leaseToken',current_setting('tpr.reader_token'),
  'assignmentEpoch',1,'storeGeneration',1,'expectedGeneration',0,'sealed',repeat('S',64)))::text,true);
select is(current_setting('tpr.custody')::jsonb->>'generation','1','reader sealed custody publishes once');
select is(atum.company_project_reader_controller(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,'{"operation":"plan"}')#>>'{reader,trustState}','active',
  'live session plus custody activates reader trust');
select throws_ok(format('select atum.company_project_reader_controller(%L,%L,%L,%L)',
  current_setting('tpr.controller'),repeat('c',64),current_setting('tpr.reader'),
  jsonb_build_object('operation','custody-put','holderId',current_setting('tpr.reader_holder')::uuid,
  'leaseToken',current_setting('tpr.reader_token'),'assignmentEpoch',1,'storeGeneration',1,
  'expectedGeneration',1,'sealed',repeat('T',64))::text),
  'PT409','matrix_request_conflict','published reader recovery identity cannot be overwritten');

select set_config('tpr.membership_plan',atum.company_project_reader_channel_members(
  current_setting('tpr.controller')::uuid,repeat('c',64),current_setting('tpr.company')::uuid,
  current_setting('tpr.channel')::uuid)::text,true);
select is(jsonb_array_length(atum.company_project_reader_membership_work(current_setting('tpr.controller')::uuid,
  repeat('c',64),null,null)->'memberships'),1,'reader assignment wakes one manager membership work item');
select is(current_setting('tpr.membership_plan')::jsonb#>>'{desiredReaders,0,readerPrincipal}',
  current_setting('tpr.reader_principal'),'membership plan names only the dedicated reader principal');
select is(current_setting('tpr.membership_plan')::jsonb->>'needsReconcile','true',
  'new reader membership is not fabricated as reconciled');
select throws_ok(format('select atum.company_project_reader_membership_reconciled(%L,%L,%L)',
  current_setting('tpr.controller'),repeat('c',64),jsonb_build_object('schemaVersion',2,'operation','reconciled',
  'companyId',current_setting('tpr.company'),'channelId',current_setting('tpr.channel'),
  'roomId','!project-reader:matrix.invalid','companyGeneration',(current_setting('tpr.membership_plan')::jsonb->>'companyGeneration')::bigint,
  'channelGeneration',(current_setting('tpr.membership_plan')::jsonb->>'channelGeneration')::bigint,
  'managerAssignmentEpoch',1,'holderId',current_setting('tpr.manager_holder')::uuid,
  'leaseToken',current_setting('tpr.manager_token'),'desiredReaderPrincipals',jsonb_build_array(gen_random_uuid()),
  'excludedReaderPrincipals','[]'::jsonb,'policyWitness',repeat('f',64))::text),
  'P0001','matrix_denied','manager cannot acknowledge a forged reader roster');
select lives_ok(format('select atum.company_project_reader_membership_reconciled(%L,%L,%L)',
  current_setting('tpr.controller'),repeat('c',64),jsonb_build_object('schemaVersion',2,'operation','reconciled',
  'companyId',current_setting('tpr.company'),'channelId',current_setting('tpr.channel'),
  'roomId','!project-reader:matrix.invalid','companyGeneration',(current_setting('tpr.membership_plan')::jsonb->>'companyGeneration')::bigint,
  'channelGeneration',(current_setting('tpr.membership_plan')::jsonb->>'channelGeneration')::bigint,
  'managerAssignmentEpoch',1,'holderId',current_setting('tpr.manager_holder')::uuid,
  'leaseToken',current_setting('tpr.manager_token'),'desiredReaderPrincipals',
  jsonb_build_array(current_setting('tpr.reader_principal')),'excludedReaderPrincipals','[]'::jsonb,
  'policyWitness',repeat('f',64))::text),'manager acknowledges the exact power-0 reader membership');
select is(atum.company_project_reader_channel_members(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.company')::uuid,current_setting('tpr.channel')::uuid)->>'needsReconcile','false',
  'current reader membership leaves no hidden manager work');
select is(atum.company_project_reader_work(current_setting('tpr.controller')::uuid,repeat('c',64),null,null)
  #>>'{readers,0,sources,0,membershipState}','ready','reader work becomes ready only after membership read-back');

select set_config('tpr.observed',clock_timestamp()::text,true);
select throws_ok(format('select atum.company_project_reader_receipt_commit(%L,%L,%L,%L)',
  current_setting('tpr.controller'),repeat('c',64),current_setting('tpr.reader'),jsonb_build_object(
  'schemaVersion',2,'operation','commit','companyId',current_setting('tpr.company'),
  'projectId',current_setting('tpr.project'),'sourceId',current_setting('tpr.channel_source'),'kind','channel',
  'authorityGeneration',(select generation from atum_private.company_workspaces where principal=current_setting('tpr.company')::uuid),
  'sourceGeneration',1,'assignmentEpoch',1,'holderId',current_setting('tpr.reader_holder')::uuid,
  'leaseToken',current_setting('tpr.reader_token'),'state','live','observedAt',current_setting('tpr.observed'),
  'roomId','!forged:matrix.invalid','throughEventId','$event:matrix.invalid','policyWitness',repeat('f',64))::text),
  'P0001','matrix_denied','forged room cannot settle a channel receipt');
select set_config('tpr.channel_receipt',jsonb_build_object('schemaVersion',2,'operation','commit',
  'companyId',current_setting('tpr.company'),'projectId',current_setting('tpr.project'),
  'sourceId',current_setting('tpr.channel_source'),'kind','channel',
  'authorityGeneration',(select generation from atum_private.company_workspaces where principal=current_setting('tpr.company')::uuid),
  'sourceGeneration',1,'assignmentEpoch',1,'holderId',current_setting('tpr.reader_holder')::uuid,
  'leaseToken',current_setting('tpr.reader_token'),'state','live','observedAt',current_setting('tpr.observed'),
  'roomId','!project-reader:matrix.invalid','throughEventId','$event:matrix.invalid',
  'policyWitness',repeat('f',64))::text,true);
select is(atum.company_project_reader_receipt_commit(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,current_setting('tpr.channel_receipt')::jsonb)->>'recorded','true',
  'current fenced channel receipt records once');
select throws_ok(format('select atum.company_project_reader_status_read(%L,%L,%L)',
  current_setting('tpr.outsider'),current_setting('tpr.company'),current_setting('tpr.project')),
  'P0001','matrix_denied','a live receipt does not weaken human audience authority');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{coverage,state}',
  'live','owner sees live only after the current receipt');
select is(atum.company_project_reader_status_read(current_setting('tpr.member')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{coverage,state}',
  'live','current project member sees the same shared coverage');
select is((select count(*)::text from atum_private.company_project_reader_receipts
  where source=current_setting('tpr.channel_source')::uuid),'1','receipt replay cannot create a second watermark row');
select is(atum.company_project_reader_receipt_commit(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,current_setting('tpr.channel_receipt')::jsonb)->>'recorded','true',
  'lost receipt response replays the exact current acknowledgement');
select throws_ok(format('select atum.company_project_reader_receipt_commit(%L,%L,%L,%L)',
  current_setting('tpr.controller'),repeat('c',64),current_setting('tpr.reader'),
  (current_setting('tpr.channel_receipt')::jsonb-'roomId'-'throughEventId'-'policyWitness'
    ||jsonb_build_object('state','attention','gapCode','history_gap'))::text),
  'PT409','matrix_request_conflict','same observed time cannot rewrite receipt meaning');
select throws_ok(format('select atum.company_project_reader_receipt_commit(%L,%L,%L,%L)',
  current_setting('tpr.controller'),repeat('c',64),current_setting('tpr.reader'),
  (current_setting('tpr.channel_receipt')::jsonb||jsonb_build_object('observedAt',
    (current_setting('tpr.observed')::timestamptz-interval '1 second')::text))::text),
  'PT409','matrix_conflict','older receipt cannot move the watermark backward');

select set_config('tpr.attention',(current_setting('tpr.channel_receipt')::jsonb-'roomId'-'throughEventId'-'policyWitness'
  ||jsonb_build_object('state','attention','gapCode','history_gap','observedAt',
    (current_setting('tpr.observed')::timestamptz+interval '1 second')::text))::text,true);
select is(atum.company_project_reader_receipt_commit(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,current_setting('tpr.attention')::jsonb)->>'recorded','true',
  'safe attention receipt records without content');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{coverage,state}',
  'attention','attention outranks a false live claim');
select set_config('tpr.channel_receipt',(current_setting('tpr.channel_receipt')::jsonb||jsonb_build_object(
  'observedAt',(current_setting('tpr.observed')::timestamptz+interval '2 seconds')::text))::text,true);
select is(atum.company_project_reader_receipt_commit(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,current_setting('tpr.channel_receipt')::jsonb)->>'recorded','true',
  'later exact scan restores live channel coverage');

select set_config('tpr.tmp',atum.company_project_sources_command(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','include_file',
    'fileId',current_setting('tpr.file')::uuid,'revision',1,'expectedSourceGeneration',1))::text,true);
select set_config('tpr.file_source',(select id::text from atum_private.company_project_sources
  where company=current_setting('tpr.company')::uuid and project=current_setting('tpr.project')::uuid
    and kind='company_file' and state='active'),true);
select is((select generation::text from atum_private.company_project_source_sets
  where company=current_setting('tpr.company')::uuid and project=current_setting('tpr.project')::uuid),'2',
  'adding the file advances the server-owned source generation');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{coverage,state}',
  'pending','source-generation drift withholds the old channel receipt');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{sources,0,receiptState}',
  'stale','generation-drifted receipt is explicit instead of live');
select is(jsonb_array_length(atum.company_project_reader_membership_work(current_setting('tpr.controller')::uuid,
  repeat('c',64),null,null)->'memberships'),1,'source-generation drift also fences reader membership');

select set_config('tpr.membership_plan',atum.company_project_reader_channel_members(
  current_setting('tpr.controller')::uuid,repeat('c',64),current_setting('tpr.company')::uuid,
  current_setting('tpr.channel')::uuid)::text,true);
select lives_ok(format('select atum.company_project_reader_membership_reconciled(%L,%L,%L)',
  current_setting('tpr.controller'),repeat('c',64),jsonb_build_object('schemaVersion',2,'operation','reconciled',
  'companyId',current_setting('tpr.company'),'channelId',current_setting('tpr.channel'),
  'roomId','!project-reader:matrix.invalid','companyGeneration',(current_setting('tpr.membership_plan')::jsonb->>'companyGeneration')::bigint,
  'channelGeneration',(current_setting('tpr.membership_plan')::jsonb->>'channelGeneration')::bigint,
  'managerAssignmentEpoch',1,'holderId',current_setting('tpr.manager_holder')::uuid,
  'leaseToken',current_setting('tpr.manager_token'),'desiredReaderPrincipals',
  jsonb_build_array(current_setting('tpr.reader_principal')),'excludedReaderPrincipals','[]'::jsonb,
  'policyWitness',repeat('f',64))::text),'manager re-acknowledges membership at source generation two');
select set_config('tpr.file_grant',atum.company_project_reader_file_grant(
  current_setting('tpr.controller')::uuid,repeat('c',64),current_setting('tpr.reader')::uuid,
  jsonb_build_object('schemaVersion',2,'operation','observe_file',
    'companyId',current_setting('tpr.company'),'projectId',current_setting('tpr.project'),
    'sourceId',current_setting('tpr.file_source'),'authorityGeneration',
    (select generation from atum_private.company_workspaces where principal=current_setting('tpr.company')::uuid),
    'sourceGeneration',2,'assignmentEpoch',1,'holderId',current_setting('tpr.reader_holder')::uuid,
    'leaseToken',current_setting('tpr.reader_token')),repeat('9',64))::text,true);
select is(current_setting('tpr.file_grant')::jsonb->>'state','ready',
  'held trusted reader receives one exact short-lived file observation grant');
select is(atum.company_drive_file_ingress_check(repeat('9',64),current_setting('tpr.file')::uuid,'download')
  ->>'fileId',current_setting('tpr.file'),'Drive ingress rechecks the reader and exact current source before bytes');
select is((select count(*)::text from atum_private.company_project_reader_file_grants
  where token_digest=repeat('9',64)),'1','file observation grant binds the exact reader term and generations');
select is(atum.company_project_reader_controller(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,jsonb_build_object('operation','lease-release','assignmentEpoch',1,
  'holderId',current_setting('tpr.reader_holder')::uuid,'leaseToken',current_setting('tpr.reader_token')))->>'held',
  'false','reader releases the first exact lease term');
select set_config('tpr.reader_holder',gen_random_uuid()::text,true);
select set_config('tpr.reader_lease',atum.company_project_reader_controller(current_setting('tpr.controller')::uuid,
  repeat('c',64),current_setting('tpr.reader')::uuid,jsonb_build_object('operation','lease-acquire',
  'holderId',current_setting('tpr.reader_holder')::uuid,'assignmentEpoch',1))::text,true);
select is(current_setting('tpr.reader_lease')::jsonb->>'held','true','reader acquires a new lease generation');
select set_config('tpr.reader_token',current_setting('tpr.reader_lease')::jsonb->>'leaseToken',true);
select throws_ok(format('select atum.company_drive_file_ingress_check(%L,%L,%L)',repeat('9',64),
  current_setting('tpr.file'),'download'),'P0001','matrix_denied',
  'old observation grant cannot cross into a new reader lease generation');
select set_config('tpr.file_grant',atum.company_project_reader_file_grant(
  current_setting('tpr.controller')::uuid,repeat('c',64),current_setting('tpr.reader')::uuid,
  jsonb_build_object('schemaVersion',2,'operation','observe_file',
    'companyId',current_setting('tpr.company'),'projectId',current_setting('tpr.project'),
    'sourceId',current_setting('tpr.file_source'),'authorityGeneration',
    (select generation from atum_private.company_workspaces where principal=current_setting('tpr.company')::uuid),
    'sourceGeneration',2,'assignmentEpoch',1,'holderId',current_setting('tpr.reader_holder')::uuid,
    'leaseToken',current_setting('tpr.reader_token')),repeat('7',64))::text,true);
select is(current_setting('tpr.file_grant')::jsonb->>'state','ready',
  'new reader term receives a separately bound observation grant');
select set_config('tpr.channel_receipt',(current_setting('tpr.channel_receipt')::jsonb||jsonb_build_object(
  'holderId',current_setting('tpr.reader_holder')::uuid,
  'leaseToken',current_setting('tpr.reader_token')))::text,true);
select throws_ok(format('select atum.company_project_reader_receipt_commit(%L,%L,%L,%L)',
  current_setting('tpr.controller'),repeat('c',64),current_setting('tpr.reader'),jsonb_build_object(
  'schemaVersion',2,'operation','commit','companyId',current_setting('tpr.company'),
  'projectId',current_setting('tpr.project'),'sourceId',current_setting('tpr.file_source'),'kind','company_file',
  'authorityGeneration',(select generation from atum_private.company_workspaces where principal=current_setting('tpr.company')::uuid),
  'sourceGeneration',2,'assignmentEpoch',1,'holderId',current_setting('tpr.reader_holder')::uuid,
  'leaseToken',current_setting('tpr.reader_token'),'state','live','observedAt',
  (current_setting('tpr.observed')::timestamptz+interval '3 seconds')::text,
  'file',atum_private.company_drive_file_ref((select f from atum_private.company_drive_files f
    where f.id=current_setting('tpr.file')::uuid))||jsonb_build_object('sha256',repeat('0',64)))::text),
  'P0001','matrix_denied','forged file hash cannot settle a file receipt');

select set_config('tpr.channel_receipt',(current_setting('tpr.channel_receipt')::jsonb||jsonb_build_object(
  'sourceGeneration',2,'observedAt',(current_setting('tpr.observed')::timestamptz+interval '4 seconds')::text))::text,true);
select is(atum.company_project_reader_receipt_commit(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,current_setting('tpr.channel_receipt')::jsonb)->>'recorded','true',
  'channel receipt advances only after the current generation membership witness');
select set_config('tpr.file_receipt',jsonb_build_object('schemaVersion',2,'operation','commit',
  'companyId',current_setting('tpr.company'),'projectId',current_setting('tpr.project'),
  'sourceId',current_setting('tpr.file_source'),'kind','company_file',
  'authorityGeneration',(select generation from atum_private.company_workspaces where principal=current_setting('tpr.company')::uuid),
  'sourceGeneration',2,'assignmentEpoch',1,'holderId',current_setting('tpr.reader_holder')::uuid,
  'leaseToken',current_setting('tpr.reader_token'),'state','live','observedAt',
  (current_setting('tpr.observed')::timestamptz+interval '5 seconds')::text,
  'file',atum_private.company_drive_file_ref((select f from atum_private.company_drive_files f
    where f.id=current_setting('tpr.file')::uuid)))::text,true);
select is(atum.company_project_reader_receipt_commit(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,current_setting('tpr.file_receipt')::jsonb)->>'recorded','true',
  'exact immutable file observation records without file bytes');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{coverage,state}',
  'live','both active sources must have current receipts before live');

update atum_private.company_drive_files set state='ready',published_at=null,
  room=null,event=null,matrix_transaction=null where id=current_setting('tpr.file')::uuid;
select throws_ok(format('select atum.company_drive_file_ingress_check(%L,%L,%L)',repeat('7',64),
  current_setting('tpr.file'),'download'),'P0001','matrix_denied',
  'an issued reader grant is denied immediately after file authority changes');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{coverage,state}',
  'pending','file unpublication invalidates live coverage without a source-generation change');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{sources,1,receiptState}',
  'stale','unpublished file receipt is explicitly stale');
select set_config('tpr.file_gap',(current_setting('tpr.file_receipt')::jsonb-'file'
  ||jsonb_build_object('state','attention','gapCode','file_unavailable','observedAt',
    (current_setting('tpr.observed')::timestamptz+interval '6 seconds')::text))::text,true);
select is(atum.company_project_reader_receipt_commit(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,current_setting('tpr.file_gap')::jsonb)->>'recorded','true',
  'reader records a safe file-unavailable gap without copying bytes');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{coverage,state}',
  'attention','current file-unavailable receipt reports attention instead of false empty or live');
select set_config('tpr.channel_pause',(current_setting('tpr.channel_receipt')::jsonb
  -'roomId'-'throughEventId'-'policyWitness'||jsonb_build_object('state','paused',
    'gapCode','backfill_pending','observedAt',
    (current_setting('tpr.observed')::timestamptz+interval '6 seconds')::text))::text,true);
select is(atum.company_project_reader_receipt_commit(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,current_setting('tpr.channel_pause')::jsonb)->>'recorded','true',
  'a second source may independently report paused');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{coverage,gapCode}',
  'file_unavailable','overall attention uses the winning attention gap rather than a paused gap');

update atum_private.company_drive_files set state='published',published_at=clock_timestamp(),
  room='!project-reader:matrix.invalid',event='$file:matrix.invalid',
  matrix_transaction='atum-cf-'||current_setting('tpr.file_request')
  where id=current_setting('tpr.file')::uuid;
select is(atum.company_project_reader_receipt_commit(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,(current_setting('tpr.file_receipt')::jsonb||jsonb_build_object(
    'observedAt',(current_setting('tpr.observed')::timestamptz+interval '7 seconds')::text)))->>'recorded','true',
  'republished exact immutable file can obtain a fresh receipt');
select set_config('tpr.channel_receipt',(current_setting('tpr.channel_receipt')::jsonb||jsonb_build_object(
  'observedAt',(current_setting('tpr.observed')::timestamptz+interval '8 seconds')::text))::text,true);
select is(atum.company_project_reader_receipt_commit(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,current_setting('tpr.channel_receipt')::jsonb)->>'recorded','true',
  'fresh channel scan clears the paused gap after file recovery');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{coverage,state}',
  'live','fresh exact file observation restores shared live coverage');

select set_config('tpr.tmp',atum.company_project_sources_command(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','withdraw',
    'sourceId',current_setting('tpr.file_source')::uuid,'expectedSourceGeneration',2))::text,true);
select is((select generation::text from atum_private.company_project_source_sets
  where company=current_setting('tpr.company')::uuid and project=current_setting('tpr.project')::uuid),'3',
  'file withdrawal advances the authoritative source generation');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{coverage,state}',
  'pending','withdrawal fences the surviving channel receipt at the new generation');
select is(jsonb_array_length(atum.company_project_reader_membership_work(current_setting('tpr.controller')::uuid,
  repeat('c',64),null,null)->'memberships'),1,'new source generation re-fences reader room membership');
select set_config('tpr.membership_plan',atum.company_project_reader_channel_members(
  current_setting('tpr.controller')::uuid,repeat('c',64),current_setting('tpr.company')::uuid,
  current_setting('tpr.channel')::uuid)::text,true);
select lives_ok(format('select atum.company_project_reader_membership_reconciled(%L,%L,%L)',
  current_setting('tpr.controller'),repeat('c',64),jsonb_build_object('schemaVersion',2,'operation','reconciled',
  'companyId',current_setting('tpr.company'),'channelId',current_setting('tpr.channel'),
  'roomId','!project-reader:matrix.invalid','companyGeneration',(current_setting('tpr.membership_plan')::jsonb->>'companyGeneration')::bigint,
  'channelGeneration',(current_setting('tpr.membership_plan')::jsonb->>'channelGeneration')::bigint,
  'managerAssignmentEpoch',1,'holderId',current_setting('tpr.manager_holder')::uuid,
  'leaseToken',current_setting('tpr.manager_token'),'desiredReaderPrincipals',
  jsonb_build_array(current_setting('tpr.reader_principal')),'excludedReaderPrincipals','[]'::jsonb,
  'policyWitness',repeat('f',64))::text),'manager re-acknowledges membership at source generation three');
select set_config('tpr.channel_receipt',(current_setting('tpr.channel_receipt')::jsonb||jsonb_build_object(
  'sourceGeneration',3,'observedAt',(current_setting('tpr.observed')::timestamptz+interval '9 seconds')::text))::text,true);
select is(atum.company_project_reader_receipt_commit(current_setting('tpr.controller')::uuid,repeat('c',64),
  current_setting('tpr.reader')::uuid,current_setting('tpr.channel_receipt')::jsonb)->>'recorded','true',
  'surviving channel records against source generation three');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{coverage,state}',
  'live','withdrawn file is excluded while the current channel stays live');

select set_config('tpr.tmp',atum.company_project_sources_command(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','withdraw',
    'sourceId',current_setting('tpr.channel_source')::uuid,'expectedSourceGeneration',3))::text,true);
select is((select generation::text from atum_private.company_project_source_sets
  where company=current_setting('tpr.company')::uuid and project=current_setting('tpr.project')::uuid),'4',
  'channel withdrawal advances the source generation and retains its tombstone');
select is(jsonb_array_length(atum.company_project_reader_membership_work(current_setting('tpr.controller')::uuid,
  repeat('c',64),null,null)->'memberships'),1,'withdrawn channel produces explicit reader-removal work');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company')::uuid,current_setting('tpr.project')::uuid)#>>'{coverage,state}',
  'empty','withdrawing every source produces explicit empty coverage');
select throws_ok(format('select atum.company_project_reader_receipt_commit(%L,%L,%L,%L)',
  current_setting('tpr.controller'),repeat('c',64),current_setting('tpr.reader'),
  (current_setting('tpr.channel_receipt')::jsonb||jsonb_build_object('sourceGeneration',4,
    'observedAt',(current_setting('tpr.observed')::timestamptz+interval '10 seconds')::text))::text),
  'P0001','matrix_denied','withdrawn channel can never receive a fresh live receipt');

select set_config('tpr.company_b',(atum.company_workspace_command(current_setting('tpr.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Project Reader Company B'))#>>'{company,id}'),true);
select set_config('tpr.tmp',atum.company_workspace_command(current_setting('tpr.owner')::uuid,'invite',
  current_setting('tpr.company_b')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('tpr.outsider'),'role','member'))::text,true);
select set_config('tpr.invitation_b',atum.company_workspace_command(current_setting('tpr.outsider')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select set_config('tpr.tmp',atum.company_workspace_command(current_setting('tpr.outsider')::uuid,'accept',
  current_setting('tpr.company_b')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('tpr.invitation_b')))::text,true);
select set_config('tpr.project_b',atum.company_workspace_command(current_setting('tpr.owner')::uuid,'create-project',
  current_setting('tpr.company_b')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Project B'))
  #>>'{projects,0,id}',true);
select set_config('tpr.tmp',atum.company_workspace_command(current_setting('tpr.owner')::uuid,'project-member',
  current_setting('tpr.company_b')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'projectId',current_setting('tpr.project_b'),'memberPrincipal',current_setting('tpr.outsider'),'included',true))::text,true);
select set_config('tpr.channel_b',atum.company_channel_command(current_setting('tpr.owner')::uuid,'create',
  current_setting('tpr.company_b')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
  'displayName','Project B','projectId',current_setting('tpr.project_b')))#>>'{channel,id}',true);
update atum_private.company_channels set state='active'
  where company=current_setting('tpr.company_b')::uuid and id=current_setting('tpr.channel_b')::uuid;
update atum_private.company_channel_rooms room set create_attempted=true,
  room='!project-reader-b:matrix.invalid',room_digest=repeat('a',64),policy_witness=repeat('b',64),
  reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
  reconciled_manager_epoch=1,reconciled_channel_state='active',
  reconciled_members=(select array_agg(m.member order by m.member)
    from atum_private.company_memberships m where m.company=room.company and m.state='active'),
  reconciled_exclusions='{}'
  from atum_private.company_workspaces w,atum_private.company_channels ch
  where room.company=current_setting('tpr.company_b')::uuid and room.channel=current_setting('tpr.channel_b')::uuid
    and w.principal=room.company and ch.company=room.company and ch.id=room.channel;
select set_config('tpr.tmp',atum.company_project_sources_command(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company_b')::uuid,current_setting('tpr.project_b')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','include_channel',
    'channelId',current_setting('tpr.channel_b')::uuid,'expectedSourceGeneration',0))::text,true);
select set_config('tpr.controller_b',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('tpr.controller_b')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('tpr.controller_b')::uuid,repeat('8',64));
select set_config('tpr.assignment_b',atum.company_project_reader_assign(current_setting('tpr.controller_b')::uuid,
  repeat('8',64),current_setting('tpr.company_b')::uuid,current_setting('tpr.project_b')::uuid,
  current_setting('tpr.issuer'),'PROJECTREADERB','@project-reader-b:matrix.invalid')::text,true);

select throws_ok(format('select atum.company_project_reader_status_read(%L,%L,%L)',
  current_setting('tpr.outsider'),current_setting('tpr.company'),current_setting('tpr.project')),
  'P0001','matrix_denied','Company-B project member learns no Company-A reader state');
select throws_ok(format('select atum.company_project_reader_status_read(%L,%L,%L)',
  current_setting('tpr.member'),current_setting('tpr.company_b'),current_setting('tpr.project_b')),
  'P0001','matrix_denied','Company-A-only project member learns no Company-B reader state');
select is(atum.company_project_reader_status_read(current_setting('tpr.owner')::uuid,
  current_setting('tpr.company_b')::uuid,current_setting('tpr.project_b')::uuid)#>>'{coverage,state}',
  'pending','overlapping current member sees only Company-B pending coverage');
select is(jsonb_array_length(atum.company_project_reader_work(current_setting('tpr.controller')::uuid,
  repeat('c',64),null,null)->'readers'),0,'Controller A never lists Controller B reader work');
select is(atum.company_project_reader_work(current_setting('tpr.controller_b')::uuid,repeat('8',64),null,null)
  #>>'{readers,0,companyId}',current_setting('tpr.company_b'),'Controller B lists only its Company-B reader');
select throws_ok(format('select atum.company_project_reader_channel_members(%L,%L,%L,%L)',
  current_setting('tpr.controller_b'),repeat('8',64),current_setting('tpr.company'),current_setting('tpr.channel')),
  'P0001','matrix_denied','Controller B cannot inspect Controller A manager membership plan');
select * from finish();
rollback;
