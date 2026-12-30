begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(sql text) returns text language plpgsql as $$
begin execute sql; return 'no error'; exception when others then return sqlstate||'/'||sqlerrm; end $$;

select atum.matrix_resolve_principal('https://w2.test','owner')->>'principal' owner,
  atum.matrix_resolve_principal('https://w2.test','member')->>'principal' member,
  atum.matrix_resolve_principal('https://w2.test','outsider')->>'principal' outsider
\gset
insert into atum_private.company_creation_allowlist(principal,note) values (:'owner','wave 2'),(:'outsider','wave 2');
insert into atum_private.aliases(handle,state,principal,generation,policy_version)
  values ('w2_member','assigned',:'member',1,1);
select atum.matrix_human_user_record(:'owner','https://w2.test','owner','@owner:w2.test'),
       atum.matrix_human_user_record(:'member','https://w2.test','member','@member:w2.test');
select atum.company_workspace_command_v11(:'owner','create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Wave Two'))#>>'{company,id}' company,
  atum.company_workspace_command_v11(:'outsider','create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Other Tenant'))#>>'{company,id}' other
\gset
select atum.company_admin_command(:'owner','invitation-create',:'company',null,
  jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','w2_member','role','member'))#>>'{invitation,id}' invitation
\gset
select atum.company_admin_command(:'member','invitation-accept',:'company',:'invitation',
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept'));
select atum.company_channel_command_v14(:'owner',:'company',null,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','create','displayName','Research','visibility','public'))->>'channelId' channel
\gset
update atum_private.company_channels set state='active' where id=:'channel';
update atum_private.company_channel_rooms set room='!research:w2.test',room_digest=repeat('a',64),create_attempted=true
  where (company,channel)=(:'company',:'channel');
select atum_private.company_member_ref(:'company',:'member') member_ref
\gset
select is(jsonb_array_length(atum.team_space_search_scope(:'member',:'company')->'rooms'),0,'browse alone gives no search scope');
select is(pg_temp.err(format('select atum.team_space_search_scope(%L,%L)',:'outsider',:'company')),
  'P0001/matrix_denied','tenant boundary on search scope');
select atum.company_channel_command_v14(:'member',:'company',:'channel',jsonb_build_object(
  'requestId',gen_random_uuid(),'operation','join','expectedChannelGeneration',
  (select generation from atum_private.company_channels where id=:'channel')));
select is(atum.team_space_search_scope(:'member',:'company')#>>'{rooms,0,roomId}','!research:w2.test',
  'an admitted channel is an allowed Matrix target');
select ok(not has_function_privilege('authenticated','atum.team_space_search_scope(uuid,uuid)','execute'),
  'search authority is private to Shell');

insert into atum_private.company_drive_spaces(company,state,desired_generation,reconciled_generation,space_id,
  root_resource,quota_bytes,reconciled_members)
  values (:'company','active',1,1,'opencloud$w2-space','{"storage":"opencloud","space":"w2-space","opaque":"root"}',
  1048576,array[:'owner'::uuid,:'member'::uuid]);
select atum.company_drive_file_reserve_v12(:'owner',jsonb_build_object('requestId',gen_random_uuid(),'companyId',:'company',
  'audience',jsonb_build_object('kind','channel','channel_id',:'channel','visibility','public'),
  'viewerAdmissionEpoch',(select admission_epoch from atum_private.company_memberships where company=:'company' and member=:'owner'),
  'audienceGeneration',(select generation from atum_private.company_channels where id=:'channel'),
  'name','results.txt','contentType','text/plain','size',12,'sha256',repeat('d',64))) reservation
\gset
select :'reservation'::jsonb#>>'{file,file_id}' file_id,:'reservation'::jsonb->>'uploadSessionId' upload_id
\gset
select is(pg_temp.err(format('select atum.team_space_index_file(%L,2,%L,%L,%L)',
  :'file_id',:'upload_id',repeat('d',64),'unverified')), 'P0001/matrix_denied','index refuses an unsettled upload');
select atum.company_drive_file_ingress_check_v12(:'upload_id',:'file_id');
select ok(atum.company_drive_file_ingress_settle_v12(:'upload_id',:'file_id','uploaded',
  '{"storage":"opencloud","space":"w2-space","opaque":"file"}','w2-file',12,'text/plain',repeat('d',64)),
  'Drive file storage settles');
select is(pg_temp.err(format('select atum.team_space_index_file(%L,2,%L,%L,%L)',
  :'file_id',:'upload_id',repeat('e',64),'unverified')), 'P0001/matrix_denied','index rejects mismatched content hash');
select ok(atum.team_space_index_file(:'file_id',2,:'upload_id',repeat('d',64),'A violet nebula'), 'broker indexes settled text');
select ok(atum.team_space_index_file(:'file_id',2,:'upload_id',repeat('d',64),'should not replace'),
  'replaying a verified hash leaves its original index unchanged');
select is(atum.team_space_file_search(:'member',:'company','nebula',10)->'items','[]'::jsonb,'unpublished text stays hidden');
savepoint abandon;
update atum_private.company_drive_files_v12 set upload_expires_at=now()-interval '1 second' where id=:'file_id';
select atum.team_space_file_index_prune();
select is((select count(*) from atum_private.team_space_file_search_text where file=:'file_id'),0::bigint,
  'a settled but abandoned upload loses its search vector');
rollback to savepoint abandon;
select is(atum.company_drive_file_publish_v12(:'owner',jsonb_build_object('requestId',gen_random_uuid(),
  'file',:'reservation'::jsonb->'file','audienceGeneration',(:'reservation'::jsonb->>'audienceGeneration')::bigint,
  'viewerAdmissionEpoch',(select admission_epoch from atum_private.company_memberships
    where company=:'company' and member=:'owner')))->>'status','ready','the file is published');
select is(atum.team_space_file_search(:'member',:'company','sults.txt',10)#>>'{items,0,file,file_id}',:'file_id',
  'filename substring search');
select is(atum.team_space_file_search(:'member',:'company','"violet nebula"',10)#>>'{items,0,file,file_id}',:'file_id',
  'text-only match identifies same file without returning an excerpt');
select is(atum.team_space_file_search(:'outsider',:'other','nebula',10)->'items','[]'::jsonb,'other tenant cannot discover file');
select is(atum.team_space_file_search(:'member',:'company','nebula',10,:'file_id',2)->'items','[]'::jsonb,'file cursor is exclusive');
delete from atum_private.team_space_file_search_text where file=:'file_id';
select is(atum.team_space_file_index_backfill(null,null)->>'spaceId','opencloud$w2-space',
  'an older published file is queued with the same Drive Space identity as a download');
select ok(not atum.team_space_file_index_backfill_settle(:'file_id',2,repeat('d',64),'other-etag','wrong'),
  'backfill will not settle a replaced object');
select ok(atum.team_space_file_index_backfill_settle(:'file_id',2,repeat('d',64),'w2-file','A violet nebula'),
  'verified historical body becomes searchable');
select is(atum.team_space_file_index_backfill(null,null),null::jsonb,'indexed files leave the backfill queue');
select ok(not has_function_privilege('authenticated','atum.team_space_index_file(uuid,integer,text,text,text)','execute'),
  'unprivileged user cannot inject text');

savepoint file_delete;
delete from atum_private.company_drive_file_v12_requests where file=:'file_id';
delete from atum_private.company_drive_files_v12 where id=:'file_id';
select is((select count(*) from atum_private.team_space_file_search_text where file=:'file_id'),0::bigint,
  'deleting an attachment erases its search vector');
rollback to savepoint file_delete;
savepoint retire;
update atum_private.company_workspaces set retired_at=now() where principal=:'company';
select is((select count(*) from atum_private.team_space_file_search_text where company=:'company'),0::bigint,
  'retiring the company erases all its search vectors');
select ok(not atum.team_space_file_index_backfill_settle(:'file_id',2,repeat('d',64),'w2-file','A violet nebula'),
  'stale backfill cannot recreate an erased search vector');
rollback to savepoint retire;

select jsonb_build_object('requestId',gen_random_uuid(),'announcement',true,'postMemberRefs','[]'::jsonb,
  'expectedChannelGeneration',(select generation from atum_private.company_channels where id=:'channel')) moderation
\gset
select is(pg_temp.err(format('select atum.team_space_channel_moderation(%L,%L,%L,%L)',:'member',:'company',:'channel',:'moderation')),
  'P0001/matrix_denied','ordinary member cannot change posting policy');
select is(atum.team_space_channel_moderation(:'owner',:'company',:'channel',:'moderation')->>'announcement','true','owner sets announcement');
select is(atum.team_space_channel_moderation(:'owner',:'company',:'channel',:'moderation')->>'replayed','true','same mutation replays');
select ok(not atum_private.team_space_can_post(:'member',:'company',:'channel'),'ordinary member is excluded from the platform posting set');
select ok(atum_private.team_space_can_post(:'owner',:'company',:'channel'),'owner can post');
select ok(not (atum.team_space_channel_moderation(:'member',:'company',:'channel') ? 'postMemberRefs'),'ordinary viewers get only their effective right');
select jsonb_build_object('requestId',gen_random_uuid(),'announcement',true,'postMemberRefs',jsonb_build_array(:'member_ref'),
  'expectedChannelGeneration',(select generation from atum_private.company_channels where id=:'channel')) grant_body
\gset
select is(atum.team_space_channel_moderation(:'owner',:'company',:'channel',:'grant_body')#>>'{postMemberRefs,0}',:'member_ref',
  'manager grants one admitted member permission');
select is(atum.team_space_channel_moderation(:'owner',:'company',:'channel',
  jsonb_set(jsonb_set(:'grant_body','{requestId}',to_jsonb(gen_random_uuid())),'{expectedChannelGeneration}',
    to_jsonb((select generation from atum_private.company_channels where id=:'channel'))))->>'channelGeneration',
  (select generation::text from atum_private.company_channels where id=:'channel'),
  'replacing the posting set with the same effective grant does not invalidate the channel fence');
select ok(atum_private.team_space_can_post(:'member',:'company',:'channel'),'granted member can post');

select jsonb_build_object('requestId',gen_random_uuid(),'targetKind','channel','targetId',:'channel',
  'sendAt',clock_timestamp()+interval '1 hour','content',jsonb_build_object('msgtype','m.text','body','offline message')) schedule
\gset
select atum.team_space_scheduled_command(:'member',:'company','create',null,:'schedule')->>'id' post
\gset
select is(atum.team_space_scheduled_command(:'member',:'company','create',null,:'schedule')->>'id',:'post','create replay has the same ID');
select is(pg_temp.err(format('select atum.team_space_scheduled_command(%L,%L,%L,null,%L)',:'member',:'company','create',
    jsonb_set(:'schedule','{content,body}','"different"'))),'PT409/request_conflict','changed input cannot reuse request');
select is(atum.team_space_scheduled_command(:'owner',:'company','list',null,null),'[]'::jsonb,'schedule belongs to the author');
select is(atum.team_space_scheduled_claim(8),'[]'::jsonb,'future post is never claimed prematurely');
select jsonb_build_object('requestId',gen_random_uuid(),'expectedRevision',1,
  'sendAt',clock_timestamp()+interval '2 hours','content',jsonb_build_object('msgtype','m.text','body','edited offline message')) edit
\gset
select is(atum.team_space_scheduled_command(:'member',:'company','edit',:'post',:'edit')->>'revision','2','edit changes revision');
select is(pg_temp.err(format('select atum.team_space_scheduled_command(%L,%L,%L,%L,%L)',:'member',:'company','edit',:'post',
  jsonb_set(:'edit','{requestId}',to_jsonb(gen_random_uuid())))),'PT409/scheduled_conflict','stale draft edit is refused');

update atum_private.team_space_scheduled_posts set send_at=now()-interval '1 minute',next_attempt=now()-interval '1 minute' where id=:'post';
select atum.team_space_scheduled_claim(8)#>>'{0,lease}' lease
\gset
select is(atum.team_space_scheduled_claim(8),'[]'::jsonb,'the live lease excludes overlapping workers');
select is(atum.team_space_scheduled_delivery(:'post',:'lease')#>>'{content,body}','edited offline message','delivery uses the latest immutable payload');
select atum.team_space_scheduled_delivery(:'post',:'lease')->>'transactionId' tx
\gset
select ok(not atum.team_space_scheduled_finish(:'post',gen_random_uuid(),'$old',null),'wrong lease cannot settle delivery');
update atum_private.team_space_scheduled_posts set lease_until=now()-interval '1 second' where id=:'post';
select is(atum.team_space_scheduled_claim(8),'[]'::jsonb,'expired lease does not defeat retry backoff');
savepoint retry_backlog;
select atum.team_space_scheduled_command(:'member',:'company','create',null,
  jsonb_set(:'schedule','{requestId}',to_jsonb(gen_random_uuid())))->>'id' recent
\gset
update atum_private.team_space_scheduled_posts set send_at=now()-interval '1 second',next_attempt=now()-interval '1 second'
  where id=:'recent';
select is(atum.team_space_scheduled_claim(8)#>>'{0,id}',:'recent','a newer due post bypasses a failed queue head');
rollback to savepoint retry_backlog;
update atum_private.team_space_scheduled_posts set next_attempt=now()-interval '1 second' where id=:'post';
select atum.team_space_scheduled_claim(8)#>>'{0,lease}' retry
\gset
select is(atum.team_space_scheduled_delivery(:'post',:'retry')->>'transactionId',:'tx','retry has the exact same native transaction');
update atum_private.company_channels set state='archived',archived_at=now() where id=:'channel';
select is(atum.team_space_scheduled_delivery(:'post',:'retry')->>'failure','destination_unavailable','archive stops a queued send');
select ok(not atum_private.team_space_can_post(:'owner',:'company',:'channel'),'archive also denies a moderator');
select ok(atum.team_space_scheduled_finish(:'post',:'retry','$already-committed',null),
  'an existing Matrix receipt still settles after an archive');
select is(atum.team_space_scheduled_claim(8),'[]'::jsonb,'settled row is never reclaimed');
update atum_private.company_channels set state='active',archived_at=null where id=:'channel';
select atum.team_space_scheduled_command(:'member',:'company','create',null,
  jsonb_set(:'schedule','{requestId}',to_jsonb(gen_random_uuid())))->>'id' cancel_post
\gset
select is(atum.team_space_scheduled_command(:'member',:'company','cancel',:'cancel_post',
  jsonb_build_object('requestId',gen_random_uuid(),'expectedRevision',1))->>'state','cancelled','author can cancel an unsent post');

select atum.team_space_scheduled_command(:'member',:'company','create',null,
  jsonb_set(:'schedule','{requestId}',to_jsonb(gen_random_uuid())))->>'id' revoked_post
\gset
update atum_private.team_space_scheduled_posts set send_at=now()-interval '1 minute',next_attempt=now()-interval '1 minute' where id=:'revoked_post';
update atum_private.company_channel_admissions set state='revoking',revoke_reason='left'
  where (company,channel,member)=(:'company',:'channel',:'member');
select is(atum.team_space_search_scope(:'member',:'company')->'rooms','[]'::jsonb,'Shell revocation immediately drops Matrix search scope');
select is(atum.team_space_file_search(:'member',:'company','nebula',10)->'items','[]'::jsonb,'revocation immediately drops file search matches');
select ok(not atum_private.team_space_can_post(:'member',:'company',:'channel'),'revocation invalidates a granular grant');
select atum.team_space_scheduled_claim(8)#>>'{0,lease}' revoked_lease
\gset
select is(atum.team_space_scheduled_delivery(:'revoked_post',:'revoked_lease')->>'failure','destination_unavailable',
  'queued post does not send after channel admission revocation');
-- Exercise the actual DELETE/INSERT in the admission helper.
savepoint rejoin;
update atum_private.company_channel_admissions set state='left',revoke_reason=null
  where (company,channel,member)=(:'company',:'channel',:'member');
select lives_ok(format('select atum_private.company_channel_admit(%L,%L,%L,%L)',
  :'company',:'channel',:'member','active'),'admit path replaces a terminal admission with a grant attached');
select is((select count(*) from atum_private.team_space_post_grants where member=:'member'),0::bigint,
  'admission replacement physically erases the grant');
rollback to savepoint rejoin;

-- Exercise the fenced reconcile path while the revoking admission still owns its grant.
select gen_random_uuid() controller,gen_random_uuid() holder
\gset
insert into atum_private.cloud_controllers(id) values(:'controller');
insert into atum_private.cloud_controller_credentials(controller,digest) values(:'controller',repeat('c',64));
select atum.company_channel_manager_assign(:'controller',repeat('c',64),'https://w2.test','W2ROSTER',
  '@controller:w2.test');
select atum.company_channel_manager_controller(:'controller',repeat('c',64),
  (select executor from atum_private.company_channel_manager where singleton),
  jsonb_build_object('operation','lease-acquire','holderId',:'holder'::uuid,'assignmentEpoch',1))->>'leaseToken' manager_lease
\gset
select jsonb_build_object('kind','channel','channelId',:'channel') target
\gset
select atum.company_room_target_plan_v15(:'controller',repeat('c',64),:'company',:'target',1) plan
\gset
select is(:'plan'::jsonb->'postingUserIds',jsonb_build_array('@owner:w2.test'),
  'schema 6 projects an exact human set after the member revocation');
select jsonb_build_object('schemaVersion',6,'companyId',:'company','target',:'target'::jsonb,
  'planGeneration',(:'plan'::jsonb->>'planGeneration')::bigint,
  'invitedMemberRefs',(select coalesce(jsonb_agg(e->>'memberRef' order by e->>'memberRef'),'[]')
    from jsonb_array_elements(:'plan'::jsonb->'desiredRecipients') e),
  'bannedMemberRefs',jsonb_build_array(:'member_ref'),
  'witnessedPossibleGrantUserIds',(select coalesce(jsonb_agg(e->>'userId' order by e->>'userId'),'[]')
    from jsonb_array_elements(:'plan'::jsonb->'possibleGrants') e),
  'metadataRevision',(:'plan'::jsonb#>>'{metadata,metadataRevision}')::bigint,
  'avatarRevision',(:'plan'::jsonb#>>'{metadata,avatarRevision}')::bigint,
  'roomMentionUserIds',:'plan'::jsonb->'roomMentionUserIds',
  'announcement',:'plan'::jsonb->'announcement','postingUserIds',:'plan'::jsonb->'postingUserIds',
  'policyWitness',repeat('a',64),
  'fence',jsonb_build_object('assignmentEpoch',1,'holderId',:'holder'::uuid,'leaseToken',:'manager_lease')) ack
\gset
select ok(not atum.team_space_moderation_ready(),'moderation requires a schema 6 receipt from the assigned controller');
select is(atum.company_room_target_reconciled_v15(:'controller',repeat('c',64),:'company',:'target',:'ack')->>'state',
  'complete','fenced reconciliation succeeds with a grant on the departing admission');
select ok(atum.team_space_moderation_ready(),'completed schema 6 reconciliation proves the current assignment');
savepoint new_assignment;
update atum_private.company_channel_manager set assignment_epoch=assignment_epoch+1 where singleton;
select ok(not atum.team_space_moderation_ready(),'a new assignment must prove schema 6 independently');
rollback to savepoint new_assignment;
select is((select count(*) from atum_private.company_channel_admissions where channel=:'channel' and member=:'member'),
  0::bigint,'reconcile prunes the terminal admission');
select is((select count(*) from atum_private.team_space_post_grants where member=:'member'),
  0::bigint,'reconcile prunes the terminal admission grant');
select atum.company_channel_command_v14(:'member',:'company',:'channel',jsonb_build_object(
  'requestId',gen_random_uuid(),'operation','join','expectedChannelGeneration',
  (select generation from atum_private.company_channels where id=:'channel')));
select ok(not atum_private.team_space_can_post(:'member',:'company',:'channel'),'rejoin cannot resurrect the old granular grant');
select is(atum.team_space_scheduled_delivery(:'revoked_post',:'revoked_lease')->>'failure','destination_unavailable',
  'rejoin cannot resurrect the old scheduled authority');
select atum.company_conversation_command_v15(:'owner','open',:'company',null,jsonb_build_object(
  'requestId',gen_random_uuid(),'participantMemberRefs',jsonb_build_array(
    atum_private.company_member_ref(:'company',:'owner'),:'member_ref')))#>>'{conversation,id}' dm
\gset
update atum_private.company_conversations set state='active' where id=:'dm';
update atum_private.company_conversation_rooms set room='!dm:w2.test',room_digest=repeat('f',64),create_state='bound'
  where conversation=:'dm';
select jsonb_build_object('requestId',gen_random_uuid(),'targetKind','conversation','targetId',:'dm',
  'sendAt',clock_timestamp()+interval '1 hour','content',jsonb_build_object('msgtype','m.text','body','offline DM')) dm_draft
\gset
select atum.team_space_scheduled_command(:'member',:'company','create',null,:'dm_draft')->>'id' dm_post
\gset
update atum_private.team_space_scheduled_posts set send_at=now()-interval '1 minute',next_attempt=now()-interval '1 minute'
  where id=:'dm_post';
select atum.team_space_scheduled_claim(8)#>>'{0,lease}' dm_lease
\gset
select is(atum.team_space_scheduled_delivery(:'dm_post',:'dm_lease')->>'roomId','!dm:w2.test',
  'conversation target resolves to the bound room');
select is(atum.team_space_scheduled_delivery(:'dm_post',:'dm_lease')->>'sender','@member:w2.test',
  'conversation target retains the scheduling author');
select is(atum.team_space_scheduled_delivery(:'dm_post',:'dm_lease')#>>'{content,body}','offline DM',
  'conversation target retains the scheduled text');
select ok(not has_function_privilege('authenticated','atum.team_space_scheduled_claim(integer)','execute'),'client cannot claim its own queue');
select * from finish();
rollback;
