begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
create role team_space_0279_public_probe nologin;
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error'; exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;
create function pg_temp.reconcile_target(p_company uuid,p_target jsonb,p_witness boolean default true)
returns jsonb language plpgsql as $$
declare v_plan jsonb; v_invited jsonb; v_banned jsonb; v_possible jsonb;
begin
  v_plan:=atum.company_room_target_plan_v12(current_setting('s.controller')::uuid,repeat('d',64),
    p_company,p_target,1);
  select coalesce(jsonb_agg(to_jsonb(e->>'memberRef') order by e->>'memberRef'),'[]'::jsonb)
    into v_invited from jsonb_array_elements(v_plan->'desiredRecipients') e;
  select coalesce(jsonb_agg(to_jsonb(e->>'memberRef') order by e->>'memberRef'),'[]'::jsonb)
    into v_banned from jsonb_array_elements(v_plan->'exclusions') e where e ? 'userId';
  select case when p_witness then coalesce(jsonb_agg(to_jsonb(e->>'userId') order by e->>'userId'),'[]'::jsonb)
    else '[]'::jsonb end into v_possible from jsonb_array_elements(v_plan->'possibleGrants') e;
  return atum.company_room_target_reconciled_v12(current_setting('s.controller')::uuid,repeat('d',64),
    p_company,p_target,jsonb_build_object('schemaVersion',3,'companyId',p_company,'target',p_target,
      'planGeneration',(v_plan->>'planGeneration')::bigint,'invitedMemberRefs',v_invited,
      'bannedMemberRefs',v_banned,'witnessedPossibleGrantUserIds',v_possible,
      'metadataRevision',(v_plan#>>'{metadata,metadataRevision}')::bigint,'policyWitness',repeat('e',64),
      'fence',jsonb_build_object('assignmentEpoch',1,'holderId',current_setting('s.holder')::uuid,
        'leaseToken',current_setting('s.lease'))));
end $$;
select set_config('s.issuer','https://conversation-v15.test/'||gen_random_uuid(),true);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'owner')->>'principal',true);
select set_config('s.member',atum.matrix_resolve_principal(current_setting('s.issuer'),'member')->>'principal',true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version)
  values('conversation_member','assigned',current_setting('s.member')::uuid,1,1);
insert into atum_private.company_creation_allowlist(principal,note) values(current_setting('s.owner')::uuid,'0279');
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Conversations'))#>>'{company,id}'),true);
select set_config('s.inv',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
  'memberHandle','conversation_member','role','member'))#>>'{invitation,id}'),true);
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting('s.member'),
  'invitation-accept',current_setting('s.company'),current_setting('s.inv'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept')),'second participant joins company');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('s.owner'),
  current_setting('s.issuer'),'owner','@owner:conversation-v15.test'),'owner receives one Matrix identity');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('s.member'),
  current_setting('s.issuer'),'member','@member:conversation-v15.test'),'member receives one Matrix identity');
select set_config('s.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('s.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('s.controller')::uuid,repeat('d',64));
select lives_ok(format('select atum.company_channel_manager_assign(%L,%L,%L,%L,%L)',
  current_setting('s.controller'),repeat('d',64),current_setting('s.issuer'),'CONVERSATIONMANAGER',
  '@manager:conversation-v15.test'),'room manager is assigned for target-union witnesses');
select set_config('s.executor',(select executor::text from atum_private.company_channel_manager where singleton),true);
select set_config('s.holder',gen_random_uuid()::text,true);
select set_config('s.lease',atum.company_channel_manager_controller(current_setting('s.controller')::uuid,repeat('d',64),
  current_setting('s.executor')::uuid,jsonb_build_object('operation','lease-acquire','holderId',
    current_setting('s.holder')::uuid,'assignmentEpoch',1))#>>'{leaseToken}',true);
select set_config('s.owner_ref',atum_private.company_member_ref(current_setting('s.company')::uuid,current_setting('s.owner')::uuid),true);
select set_config('s.member_ref',atum_private.company_member_ref(current_setting('s.company')::uuid,current_setting('s.member')::uuid),true);
select is(pg_temp.err(format('select atum.company_conversation_command_v15(%L,%L,%L,null,%L)',
  current_setting('s.owner'),'open',current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),
    'participantMemberRefs',jsonb_build_array(repeat('A',43),repeat('B',43))))),
  'P0001/participant_unavailable/','all-unknown participant refs return the closed validator error, never raw 23502');
select is(pg_temp.err(format('select atum.company_conversation_command_v15(%L,%L,%L,null,%L)',
  current_setting('s.owner'),'open',current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),
    'participantMemberRefs',jsonb_build_array(current_setting('s.owner_ref'),repeat('B',43))))),
  'P0001/participant_unavailable/','a mixed known/unknown participant set returns the same closed error');
select set_config('s.req',gen_random_uuid()::text,true);
select set_config('s.open',atum.company_conversation_command_v15(current_setting('s.owner')::uuid,'open',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',current_setting('s.req')::uuid,
  'participantMemberRefs',jsonb_build_array(current_setting('s.member_ref'),current_setting('s.owner_ref'))))::text,true);
select is(current_setting('s.open')::jsonb->>'schemaVersion','6','open returns schemaVersion 6');
select is(current_setting('s.open')::jsonb#>>'{conversation,kind}','dm','two participants form a DM');
select matches(current_setting('s.open')::jsonb#>>'{conversation,participantSetDigest}','^[a-f0-9]{64}$',
  'conversation identity is one canonical SHA-256 digest');
select set_config('s.conversation',current_setting('s.open')::jsonb#>>'{conversation,id}',true);
select is((atum.company_conversation_command_v15(current_setting('s.owner')::uuid,'open',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',current_setting('s.req')::uuid,
  'participantMemberRefs',jsonb_build_array(current_setting('s.member_ref'),current_setting('s.owner_ref'))))->>'replayed'),
  'true','same actor request replays');
select is((atum.company_conversation_command_v15(current_setting('s.member')::uuid,'open',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
  'participantMemberRefs',jsonb_build_array(current_setting('s.owner_ref'),current_setting('s.member_ref'))))#>>'{conversation,id}'),
  current_setting('s.conversation'),'request order and actor converge on one conversation');
select matches((select prosrc from pg_proc where oid=
  $sig$atum.company_conversation_command_v15(uuid,text,uuid,uuid,jsonb)$sig$::regprocedure),
  $pattern$on conflict[(]company,participant_digest[)]( where converted_at is null)? do update$pattern$,
  $label$the unique participant digest is an atomic ON CONFLICT convergence path for concurrent opens$label$);
select is(jsonb_array_length(atum.company_conversation_read_v15(current_setting('s.member')::uuid,'directory',
  current_setting('s.company')::uuid,null)->'conversations'),1,'participant directory contains the conversation');
select is((atum.company_conversation_command_v15(current_setting('s.member')::uuid,'hidden',
  current_setting('s.company')::uuid,current_setting('s.conversation')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'hidden',true))->>'hidden'),'true','hidden is per participant');
select set_config('s.owner_epoch',(select admission_epoch::text from atum_private.company_memberships
  where company=current_setting('s.company')::uuid and member=current_setting('s.owner')::uuid),true);
select set_config('s.target',jsonb_build_object('kind','conversation','conversationId',current_setting('s.conversation')::uuid,
  'conversationKind','dm','participantSetDigest',current_setting('s.open')::jsonb#>>'{conversation,participantSetDigest}')::text,true);
do $compat$ begin
  if exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='company_conversation_rooms' and column_name='room_digest') then
    update atum_private.company_conversation_rooms set room='!dm:conversation-v15.test',
      room_digest=repeat('f',64),create_state='bound'
      where company=current_setting('s.company')::uuid and conversation=current_setting('s.conversation')::uuid;
  else
    update atum_private.company_conversation_rooms set room='!dm:conversation-v15.test'
      where company=current_setting('s.company')::uuid and conversation=current_setting('s.conversation')::uuid;
  end if;
end $compat$;
select is((atum.company_room_target_plan_v12(current_setting('s.controller')::uuid,repeat('d',64),
  current_setting('s.company')::uuid,current_setting('s.target')::jsonb,1)->>'schemaVersion'),'3',
  'conversation manager plan uses the target-union schema');
select is((pg_temp.reconcile_target(current_setting('s.company')::uuid,current_setting('s.target')::jsonb)->>'state'),
  'complete','conversation target stores an exact initial reconciliation');

select set_config('s.channel',(select id::text from atum_private.company_channels
  where company=current_setting('s.company')::uuid and system_key='default'),true);
update atum_private.company_channels set state='active' where id=current_setting('s.channel')::uuid;
update atum_private.company_channel_rooms set create_attempted=true,room='!general:conversation-v15.test',
  room_digest=repeat('a',64) where channel=current_setting('s.channel')::uuid;
select set_config('s.channel_target',jsonb_build_object('kind','channel','channelId',current_setting('s.channel')::uuid)::text,true);
select is((atum.company_room_target_plan_v12(current_setting('s.controller')::uuid,repeat('d',64),
  current_setting('s.company')::uuid,current_setting('s.channel_target')::jsonb,1)->>'schemaVersion'),'3',
  'channel manager plan is normalized to the same target-union schema');
select is((pg_temp.reconcile_target(current_setting('s.company')::uuid,current_setting('s.channel_target')::jsonb)->>'state'),
  'complete','channel target executes the same reconciliation witness relation');
select is((atum.company_channel_room_lifecycle_v11(current_setting('s.controller')::uuid,repeat('d',64),
  current_setting('s.company')::uuid,current_setting('s.channel')::uuid,jsonb_build_object('operation','plan'))
  ->>'roomState'),'ready','a complete 1.2 channel acknowledgement flips the v1 lifecycle state to ready');

insert into atum_private.company_drive_spaces(company,state,desired_generation,reconciled_generation,space_id,
  root_resource,quota_bytes,reconciled_members) values(current_setting('s.company')::uuid,'active',1,1,'space-0279',
  jsonb_build_object('storage','opencloud','space','space-0279','opaque','root'),1048576,
  array[current_setting('s.owner')::uuid,current_setting('s.member')::uuid]);
select set_config('s.file_reserve',atum.company_drive_file_reserve_v12(current_setting('s.owner')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'companyId',current_setting('s.company')::uuid,
    'audience',jsonb_build_object('kind','conversation','conversation_id',current_setting('s.conversation')::uuid),
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,'audienceGeneration',1,
    'name','brief.pdf','contentType','application/pdf','size',1024,'sha256',repeat('d',64)))::text,true);
select is(current_setting('s.file_reserve')::jsonb->>'schemaVersion','2','conversation file reserve returns schemaVersion 2');
select is(current_setting('s.file_reserve')::jsonb#>>'{file,audience,kind}','conversation',
  'file reserve stores a real conversation target rather than a fake channel');
select set_config('s.file',(current_setting('s.file_reserve')::jsonb->'file')::text,true);
select set_config('s.file_id',current_setting('s.file_reserve')::jsonb#>>'{file,file_id}',true);
select is((atum.company_drive_file_status_v12(current_setting('s.owner')::uuid,jsonb_build_object(
  'file',current_setting('s.file')::jsonb,'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,
  'audienceGeneration',1))->>'status'),'reserved','status sees the durable reserved row');
set local role service_role;
select is((atum.company_drive_file_status_v12(current_setting('s.owner')::uuid,jsonb_build_object(
  'file',current_setting('s.file')::jsonb,'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,
  'audienceGeneration',1))->>'status'),'reserved','service_role exercises file status under its real role');
reset role;
select is(pg_temp.err(format('select atum.company_drive_file_publish_v12(%L,%L)',current_setting('s.owner'),
  jsonb_build_object('requestId',gen_random_uuid(),'file',current_setting('s.file')::jsonb,
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,'audienceGeneration',1))),
  'PT503/provider_unavailable/','publish cannot fabricate ready before ingress verifies the immutable bytes');
select is((atum.company_drive_file_ingress_check_v12(
  (current_setting('s.file_reserve')::jsonb->>'uploadSessionId')::uuid,current_setting('s.file_id')::uuid)->>'fileId'),
  current_setting('s.file_id'),'upload session resolves only its exact private file');
select ok(atum.company_drive_file_ingress_settle_v12(
  (current_setting('s.file_reserve')::jsonb->>'uploadSessionId')::uuid,current_setting('s.file_id')::uuid,'uploaded',
  jsonb_build_object('storage','opencloud','space','space-0279','opaque','file-0279'),'etag-0279',1024,
  'application/pdf',repeat('d',64)),'ingress settles only matching observed size, type, hash and private resource');
select is((atum.company_drive_file_status_v12(current_setting('s.owner')::uuid,jsonb_build_object(
  'file',current_setting('s.file')::jsonb,'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,
  'audienceGeneration',1))->>'status'),'uploading','uploaded-but-unpublished bytes remain non-ready to native clients');
select set_config('s.member_epoch',(select admission_epoch::text from atum_private.company_memberships
  where company=current_setting('s.company')::uuid and member=current_setting('s.member')::uuid),true);
select is(pg_temp.err(format('select atum.company_drive_file_publish_v12(%L,%L)',current_setting('s.member'),
  jsonb_build_object('requestId',gen_random_uuid(),'file',current_setting('s.file')::jsonb,
    'viewerAdmissionEpoch',current_setting('s.member_epoch')::bigint,'audienceGeneration',1))),
  '42501/audience_revoked/','publish is bound to the uploader even for another admitted participant');
select set_config('s.file_publish',atum.company_drive_file_publish_v12(current_setting('s.owner')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'file',current_setting('s.file')::jsonb,
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,'audienceGeneration',1))::text,true);
select is(current_setting('s.file_publish')::jsonb->>'status','ready','publish verifies the immutable reference and marks ready');
select set_config('s.grant_req',gen_random_uuid()::text,true);
select set_config('s.file_grant',atum.company_drive_file_download_grant_v12(current_setting('s.owner')::uuid,
  jsonb_build_object('requestId',current_setting('s.grant_req')::uuid,'file',current_setting('s.file')::jsonb,
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,'audienceGeneration',1))::text,true);
select matches(current_setting('s.file_grant')::jsonb->>'downloadGrantId','^[a-f0-9-]{36}$',
  'download grant is an opaque stored id with no URL or token');
select is((atum.company_drive_file_download_check_v12(
  (current_setting('s.file_grant')::jsonb->>'downloadGrantId')::uuid,current_setting('s.file_id')::uuid)
  #>>'{resource,opaque}'),'file-0279','Drive ingress rechecks the scoped grant before returning the private resource');
select is((atum.company_drive_file_download_grant_v12(current_setting('s.owner')::uuid,
  jsonb_build_object('requestId',current_setting('s.grant_req')::uuid,'file',current_setting('s.file')::jsonb,
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,'audienceGeneration',1))->>'replayed'),
  'true','download grant replay returns the same recorded grant');
select set_config('s.member_file_grant',atum.company_drive_file_download_grant_v12(current_setting('s.member')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'file',current_setting('s.file')::jsonb,
    'viewerAdmissionEpoch',current_setting('s.member_epoch')::bigint,'audienceGeneration',1))::text,true);
select set_config('s.preview_req',jsonb_build_object('requestId',gen_random_uuid(),'file',current_setting('s.file')::jsonb,
  'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,'audienceGeneration',1,'transformVersion',1)::text,true);
select is((atum.company_drive_file_preview_v12(current_setting('s.owner')::uuid,
  current_setting('s.preview_req')::jsonb)->>'_error'),'preview_unavailable',
  'preview request records a private pending scope without fabricating provider output');
select is(pg_temp.err(format('select atum.company_drive_file_preview_v12(%L,%L)',current_setting('s.owner'),
  current_setting('s.preview_req')::jsonb||jsonb_build_object('transformVersion',2))),
  'PT409/preview_scope_mismatch/','pending preview reserves its actor-scoped request id and immutable scope');
select set_config('s.preview',(select id::text from atum_private.company_drive_file_previews_v12
  where file=current_setting('s.file_id')::uuid),true);
select set_config('s.preview_scope',(select scope_digest from atum_private.company_drive_file_previews_v12
  where id=current_setting('s.preview')::uuid),true);
select ok(atum.company_drive_file_preview_settle_v12(current_setting('s.preview')::uuid,
  current_setting('s.preview_scope'),'image/png',2048),'preview worker settles the exact private scope');
select is((atum.company_drive_file_preview_v12(current_setting('s.owner')::uuid,
  current_setting('s.preview_req')::jsonb)->>'previewId'),current_setting('s.preview'),
  'settled preview returns only the scoped id and bounded metadata');

select set_config('s.file_channel',atum.company_channel_command_v14(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'operation','create',
    'displayName','File history','visibility','public'))#>>'{channelId}',true);
update atum_private.company_channels set state='active' where id=current_setting('s.file_channel')::uuid;
select set_config('s.file_channel_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.file_channel')::uuid),true);
select set_config('s.channel_file',atum.company_drive_file_reserve_v12(current_setting('s.owner')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'companyId',current_setting('s.company')::uuid,
    'audience',jsonb_build_object('kind','channel','channel_id',current_setting('s.file_channel')::uuid,'visibility','public'),
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,
    'audienceGeneration',current_setting('s.file_channel_gen')::bigint,
    'name','channel.txt','contentType','text/plain','size',7,'sha256',repeat('f',64)))::text,true);
select is(current_setting('s.channel_file')::jsonb#>>'{file,audience,visibility}','public',
  'the same reserve RPC stores immutable channel visibility');
select set_config('s.channel_file_ref',(current_setting('s.channel_file')::jsonb->'file')::text,true);
select set_config('s.channel_file_id',current_setting('s.channel_file')::jsonb#>>'{file,file_id}',true);
select set_config('s.channel_upload',current_setting('s.channel_file')::jsonb->>'uploadSessionId',true);
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.member'),
  current_setting('s.company'),current_setting('s.file_channel'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','join','expectedChannelGeneration',current_setting('s.file_channel_gen')::bigint)),
  'an unrelated participant joins the file channel');
select lives_ok(format('select atum.company_drive_file_status_v12(%L,%L)',current_setting('s.owner'),
  jsonb_build_object('file',current_setting('s.channel_file_ref')::jsonb,
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,
    'audienceGeneration',current_setting('s.file_channel_gen')::bigint)),
  'an unrelated join does not kill the file at its reserve generation');
select set_config('s.file_channel_current',(select generation::text from atum_private.company_channels
  where id=current_setting('s.file_channel')::uuid),true);
select lives_ok(format('select atum.company_drive_file_status_v12(%L,%L)',current_setting('s.owner'),
  jsonb_build_object('file',current_setting('s.channel_file_ref')::jsonb,
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,
    'audienceGeneration',current_setting('s.file_channel_current')::bigint)),
  'the current generation also reads the existing file');
select set_config('s.member_channel_gen',(select generation::text from atum_private.company_channel_admissions
  where company=current_setting('s.company')::uuid and channel=current_setting('s.file_channel')::uuid
    and member=current_setting('s.member')::uuid),true);
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.member'),
  current_setting('s.company'),current_setting('s.file_channel'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','leave','expectedChannelGeneration',current_setting('s.file_channel_current')::bigint,
    'expectedAdmissionGeneration',current_setting('s.member_channel_gen')::bigint)),
  'the unrelated participant leaves');
select set_config('s.file_channel_current',(select generation::text from atum_private.company_channels
  where id=current_setting('s.file_channel')::uuid),true);
select lives_ok(format('select atum.company_drive_file_status_v12(%L,%L)',current_setting('s.owner'),
  jsonb_build_object('file',current_setting('s.channel_file_ref')::jsonb,
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,
    'audienceGeneration',current_setting('s.file_channel_current')::bigint)),
  'another participant leaving does not remove the owner read');
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.owner'),
  current_setting('s.company'),current_setting('s.file_channel'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','update_metadata','expectedChannelGeneration',current_setting('s.file_channel_current')::bigint,
    'topic','Renamed metadata')),'metadata changes advance the channel without revoking existing reads');
select set_config('s.file_channel_current',(select generation::text from atum_private.company_channels
  where id=current_setting('s.file_channel')::uuid),true);
select lives_ok(format('select atum.company_drive_file_status_v12(%L,%L)',current_setting('s.owner'),
  jsonb_build_object('file',current_setting('s.channel_file_ref')::jsonb,
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,
    'audienceGeneration',current_setting('s.file_channel_current')::bigint)),
  'metadata changes retain reads');
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.owner'),
  current_setting('s.company'),current_setting('s.file_channel'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','archive','expectedChannelGeneration',current_setting('s.file_channel_current')::bigint)),
  'the file channel archives');
select set_config('s.file_channel_current',(select generation::text from atum_private.company_channels
  where id=current_setting('s.file_channel')::uuid),true);
select lives_ok(format('select atum.company_drive_file_status_v12(%L,%L)',current_setting('s.owner'),
  jsonb_build_object('file',current_setting('s.channel_file_ref')::jsonb,
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,
    'audienceGeneration',current_setting('s.file_channel_current')::bigint)),
  'archive blocks writes but retains admitted reads');
update atum_private.company_drive_files_v12 set upload_expires_at=clock_timestamp()-interval '1 second'
  where id=current_setting('s.channel_file_id')::uuid;
select is(pg_temp.err(format('select atum.company_drive_file_ingress_check_v12(%L,%L)',
  current_setting('s.channel_upload'),current_setting('s.channel_file_id'))),
  'P0001/matrix_denied/','expired upload sessions grant no provider write');
select is((atum.company_drive_file_status_v12(current_setting('s.owner')::uuid,jsonb_build_object(
  'file',current_setting('s.channel_file_ref')::jsonb,'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,
  'audienceGeneration',current_setting('s.file_channel_current')::bigint))->>'status'),'failed',
  'an expired reserved row becomes terminal failed');
select ok(atum.company_file_audience_v12(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  'conversation',current_setting('s.conversation')::uuid,1,1),'conversation file audience accepts a current participant epoch');
select ok(not atum.company_file_audience_v12(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  'conversation',current_setting('s.conversation')::uuid,99,1),'stale viewer epoch denies the next file check');
select has_function('atum','company_room_target_plan_v12',array['uuid','text','uuid','jsonb','bigint'],
  'manager target-union plan RPC exists');
select has_function('atum','company_room_target_reconciled_v12',array['uuid','text','uuid','jsonb','jsonb'],
  'manager target-union reconciled RPC exists');
with expected(signature,service_execute,ingress_execute) as (values
  ('atum_private.company_conversation_digest(uuid,text,uuid[])',false,false),
  ('atum_private.company_conversation_audience(uuid,uuid,uuid)',false,false),
  ('atum_private.company_conversation_membership_changed()',false,false),
  ('atum_private.company_conversation_projection(uuid,uuid,uuid)',false,false),
  ('atum_private.company_file_reader_fence_v12(uuid,uuid,text,uuid)',false,false),
  ('atum_private.company_file_target_assert_v12(uuid,uuid,jsonb,bigint,bigint,boolean)',false,false),
  ('atum_private.company_drive_file_ref_v12(atum_private.company_drive_files_v12)',false,false),
  ('atum_private.company_drive_file_assert_v12(uuid,jsonb,bigint,bigint,boolean)',false,false),
  ('atum_private.company_drive_file_request_v12(uuid,uuid,text,uuid,jsonb,jsonb)',false,false),
  ('atum.company_member_removal_complete_pre_0279(uuid,text,uuid,uuid)',false,false),
  ('atum.company_conversation_read_v15(uuid,text,uuid,uuid)',true,false),
  ('atum.company_conversation_command_v15(uuid,text,uuid,uuid,jsonb)',true,false),
  ('atum.company_file_audience_v12(uuid,uuid,text,uuid,bigint,bigint)',true,false),
  ('atum.company_drive_file_reserve_v12(uuid,jsonb)',true,false),
  ('atum.company_drive_file_publish_v12(uuid,jsonb)',true,false),
  ('atum.company_drive_file_status_v12(uuid,jsonb)',true,false),
  ('atum.company_drive_file_download_grant_v12(uuid,jsonb)',true,false),
  ('atum.company_drive_file_preview_v12(uuid,jsonb)',true,false),
  ('atum.company_drive_file_preview_settle_v12(uuid,text,text,integer)',false,true),
  ('atum.company_drive_file_ingress_check_v12(uuid,uuid)',false,true),
  ('atum.company_drive_file_ingress_settle_v12(uuid,uuid,text,jsonb,text,integer,text,text)',false,true),
  ('atum.company_drive_file_download_check_v12(uuid,uuid)',false,true),
  ('atum.company_room_target_plan_v12(uuid,text,uuid,jsonb,bigint)',true,false),
  ('atum.company_room_target_reconciled_v12(uuid,text,uuid,jsonb,jsonb)',true,false),
  ('atum.company_member_removal_complete(uuid,text,uuid,uuid)',true,false)
), roles(role_name,role_label) as (values
  ('anon','anon'),('authenticated','authenticated'),
  ('team_space_0279_public_probe','PUBLIC'),('service_role','service_role'),
  ('atum_drive_ingress','atum_drive_ingress')
)
select is(has_function_privilege(role_name,signature,'EXECUTE'),case
    when role_name='service_role' then service_execute
    when role_name='atum_drive_ingress' then ingress_execute else false end,
  signature||' EXECUTE for '||role_label) from expected cross join roles;
select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_drive_files_v12'::regclass,'atum_private.company_drive_file_v12_requests'::regclass,
  'atum_private.company_drive_file_download_grants_v12'::regclass,
  'atum_private.company_drive_file_previews_v12'::regclass)),'all file v1.2 storage is private under RLS');
select set_config('s.member_ref',atum_private.company_member_ref(current_setting('s.company')::uuid,current_setting('s.member')::uuid),true);
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'remove-member',
  current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberRef',current_setting('s.member_ref'))),
  'company removal starts while channel and conversation witnesses remain');
select is((select state from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.member')::uuid),'revoking','possible room access prevents immediate company removal');
select is((select state from atum_private.company_conversations where id=current_setting('s.conversation')::uuid),
  'read_only','the one-person DM flips read-only in the membership write transaction');
select lives_ok(format('select atum.company_drive_file_status_v12(%L,%L)',current_setting('s.owner'),
  jsonb_build_object('file',current_setting('s.file')::jsonb,
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,'audienceGeneration',1)),
  'the surviving DM participant retains the old-generation file read');
select lives_ok(format('select atum.company_drive_file_status_v12(%L,%L)',current_setting('s.owner'),
  jsonb_build_object('file',current_setting('s.file')::jsonb,
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,'audienceGeneration',2)),
  'the current read-only generation also reads the existing DM file');
update atum_private.company_drive_spaces set reconciled_generation=desired_generation,state='active'
  where company=current_setting('s.company')::uuid;
select lives_ok(format('select atum.company_drive_file_download_check_v12(%L,%L)',
  current_setting('s.file_grant')::jsonb->>'downloadGrantId',current_setting('s.file_id')),
  'the surviving participant keeps an outstanding DM grant');
select is(pg_temp.err(format('select atum.company_drive_file_download_check_v12(%L,%L)',
  current_setting('s.member_file_grant')::jsonb->>'downloadGrantId',current_setting('s.file_id'))),
  '42501/audience_revoked/','an outstanding grant dies when its reader is removed');
select is(pg_temp.err(format('select atum.company_drive_file_reserve_v12(%L,%L)',current_setting('s.owner'),
  jsonb_build_object('requestId',gen_random_uuid(),'companyId',current_setting('s.company')::uuid,
    'audience',jsonb_build_object('kind','conversation','conversation_id',current_setting('s.conversation')::uuid),
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,'audienceGeneration',2,
    'name','blocked.txt','contentType','text/plain','size',1,'sha256',repeat('b',64)))),
  '42501/audience_revoked/','one-person DM refuses writes without needing a read-side state flip');
select is((pg_temp.reconcile_target(current_setting('s.company')::uuid,current_setting('s.channel_target')::jsonb)->>'state'),
  'complete','channel target accepts the symmetric ban witness');
select is((select state from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.member')::uuid),case
    when to_regclass('atum_private.company_member_removal_conversations') is null then 'removed' else 'revoking' end,
  'offboarding waits only for room authorities installed at the current migration head');
select lives_ok(format('select pg_temp.reconcile_target(%L,%L)',current_setting('s.company'),
  current_setting('s.target')::jsonb),'0286 conversation witness completes the remaining offboarding gate')
  where to_regclass('atum_private.company_member_removal_conversations') is not null;
select is((select state from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.member')::uuid),'removed','all installed room witnesses complete offboarding')
  where to_regclass('atum_private.company_member_removal_conversations') is not null;
select is((atum.company_conversation_read_v15(current_setting('s.owner')::uuid,'read',current_setting('s.company')::uuid,
  current_setting('s.conversation')::uuid)#>>'{conversation,state}'),'read_only',
  'below two effective participants makes the immutable conversation read-only');
select lives_ok(format('select atum.company_drive_file_status_v12(%L,%L)',current_setting('s.owner'),
  jsonb_build_object('file',current_setting('s.file')::jsonb,
    'viewerAdmissionEpoch',current_setting('s.owner_epoch')::bigint,'audienceGeneration',1)),
  'read-only generation changes do not revoke the surviving participant');
select is(pg_temp.err(format('select atum.company_conversation_read_v15(%L,%L,%L,%L)',current_setting('s.member'),
  'read',current_setting('s.company'),current_setting('s.conversation'))),
  'P0001/matrix_denied/','removed participant cannot reopen the old target');
select is(pg_temp.err(format('select atum.company_conversation_read_v15(%L,%L,%L,%L)',current_setting('s.member'),
  'read',current_setting('s.company'),gen_random_uuid())),
  'P0001/matrix_denied/','a removed participant gets the same answer for an unknown conversation target');
select is(pg_temp.err(format('select atum.company_drive_file_status_v12(%L,%L)',current_setting('s.member'),
  jsonb_build_object('file',jsonb_set(current_setting('s.file')::jsonb,'{file_id}',to_jsonb(gen_random_uuid())),
    'viewerAdmissionEpoch',current_setting('s.member_epoch')::bigint,'audienceGeneration',1))),
  '42501/audience_revoked/','file audience is checked before an unknown file id can become an existence oracle');
select * from finish();
rollback;
