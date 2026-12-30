begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir fixtures/0467_company_host.seed.sql
create function pg_temp.req(op text,payload jsonb) returns jsonb language sql as $$
 select jsonb_build_object('profile','atum.company-host/1','binding',atum.company_host_binding('d0-company-runtime'),
 'processCredentialId',repeat('a',64),'operationId','native-publication','effectId','native-stable-effect',
 'source',jsonb_build_object('kind','schedule','job',case when op like 'welcome.%' then '000000000004' when op like 'reminders.%' then '000000000003' else '000000000002' end,'purpose',case when op like 'welcome.%' then 'company-welcome'
   when op like 'reminders.%' then 'company-reminders' else 'company-project-refresh' end,'scheduledAt',1794528000000::bigint),
 'call',jsonb_build_object('operation',op,'payload',payload))
$$;
create function pg_temp.run(op text,payload jsonb,verified jsonb default null) returns jsonb language sql as $$
 select atum.company_host_execute('d0-company-runtime',pg_temp.req(op,payload),verified)
$$;

-- Real evidence application and retraction, retaining the CoS actor. The trusted
-- verified facts here are fixture Synapse observations, not fields in host JSON.
select set_config('d0.evidence',jsonb_build_object('schemaVersion',1,'operation','propose','requestId',gen_random_uuid(),
 'companyId',current_setting('d0.company'),'channelId',current_setting('d0.channel'),'eventId','$d0-source',
 'actionDigest',repeat('1',64),'cardId',null,'expectedCardRevision',null,'proposal',jsonb_build_object('title','D0 source suggestion'))::text,true);
select set_config('d0.verified',jsonb_build_object('companyId',current_setting('d0.company'),'channelId',current_setting('d0.channel'),
 'eventId','$d0-source','threadRootEventId','$d0-source','memberPrincipal',current_setting('d0.owner'),
 'memberRef',atum_private.company_member_ref(current_setting('d0.company')::uuid,current_setting('d0.owner')::uuid),
 'agentPrincipal',current_setting('d0.agent'),'acceptanceKind','ambiguous','admissionGeneration',1,
 'authorityGeneration',(select generation from atum_private.company_workspaces where principal=current_setting('d0.company')::uuid),
 'channelGeneration',(select generation from atum_private.company_channels where id=current_setting('d0.channel')::uuid),
 'observedStreamPosition',1,'factsStreamPosition',1,'scopeDigest',repeat('2',64),'at',clock_timestamp(),'revisionEventId',null)::text,true);
select set_config('d0.evidence_result',pg_temp.run('board.evidence',current_setting('d0.evidence')::jsonb,current_setting('d0.verified')::jsonb)::text,true);
select is(current_setting('d0.evidence_result')::jsonb->>'state','suggested','real host evidence remains a suggestion without accepted human authority');
select is(current_setting('d0.evidence_result')::jsonb#>>'{card,createdBy,agentPrincipal}',current_setting('d0.agent'),'CoS authorship is not forged as the sponsor');
select set_config('d0.card',current_setting('d0.evidence_result')::jsonb#>>'{card,cardId}',true);
select lives_ok(format('select pg_temp.run(%L,%L)','board.card',jsonb_build_object('cardId',current_setting('d0.card'))),'host reads native card');
select lives_ok(format('select pg_temp.run(%L,%L)','board.activity',jsonb_build_object('schemaVersion',1,'cardId',current_setting('d0.card'),'cursor',null,'limit',50)),'host reads native activity');
select is(pg_temp.run('board.evidence',current_setting('d0.evidence')::jsonb,current_setting('d0.verified')::jsonb)->>'state','duplicate','stable evidence request replays its native receipt');
select throws_ok(format('select pg_temp.run(%L,%L,%L)','board.evidence',
 jsonb_set(current_setting('d0.evidence')::jsonb,'{requestId}',to_jsonb(gen_random_uuid()))||jsonb_build_object('cardId',current_setting('d0.card'),'expectedCardRevision',999),
 current_setting('d0.verified')),'P0001','matrix_denied','stale board revision cannot overwrite current card');

-- Existing publication identity only; no reader lease, session or custody exists.
insert into atum_private.company_projects(company,display_name,created_by)
 values(current_setting('d0.company')::uuid,'D0 project',current_setting('d0.owner')::uuid);
select set_config('d0.project',(select id::text from atum_private.company_projects where company=current_setting('d0.company')::uuid and display_name='D0 project'),true);
insert into atum_private.company_project_members values(current_setting('d0.company')::uuid,current_setting('d0.project')::uuid,current_setting('d0.owner')::uuid);
update atum_private.company_channels set project=current_setting('d0.project')::uuid where id=current_setting('d0.channel')::uuid;
update atum_private.company_channel_rooms room set reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
 reconciled_members=atum_private.company_channel_expected_members(room.company,room.channel),reconciled_exclusions=atum_private.company_channel_expected_exclusions(room.company,room.channel)
 from atum_private.company_workspaces w,atum_private.company_channels ch where room.company=current_setting('d0.company')::uuid and w.principal=room.company and ch.id=room.channel;
select atum.company_project_sources_command(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,current_setting('d0.project')::uuid,
 jsonb_build_object('requestId',gen_random_uuid(),'operation','include_channel','expectedSourceGeneration',0,'channelId',current_setting('d0.channel')));
select atum.company_project_reader_assign(current_setting('d0.controller')::uuid,repeat('c',64),current_setting('d0.company')::uuid,current_setting('d0.project')::uuid,
 current_setting('d0.issuer'),'D0READER','@d0reader:company-host.invalid');
select set_config('d0.private_card',gen_random_uuid()::text,true);
select atum.company_board_command_v11(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,
 jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','create','cardId',current_setting('d0.private_card'),'title','Public task with restricted project tag'));
select atum.company_board_command_v11(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,
 jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','patch','cardId',current_setting('d0.private_card'),'expectedCardRevision',1,'patch',jsonb_build_object('projectId',current_setting('d0.project'))));
select is(pg_temp.run('board.card',jsonb_build_object('cardId',current_setting('d0.private_card')))->'projectId','null'::jsonb,'company-common read hides a restricted project identifier');
select is(pg_temp.run('board.card',jsonb_build_object('cardId',current_setting('d0.private_card')))->>'title','Public task with restricted project tag','redacting a project tag does not erase a public accepted card');
select ok(position(current_setting('d0.project') in pg_temp.run('board.activity',jsonb_build_object('schemaVersion',1,'cardId',current_setting('d0.private_card'),'cursor',null,'limit',50))::text)=0,
 'activity does not leak private project tags through change history');
savepoint evidence_projection;
update atum_private.company_board_cards set project=current_setting('d0.project')::uuid where company=current_setting('d0.company')::uuid and id=current_setting('d0.card')::uuid;
select is(atum_private.company_board_card_document(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,current_setting('d0.card')::uuid)->>'projectId',
 current_setting('d0.project'),'fixture owner can see the restricted tag under the human API');
select is(pg_temp.run('board.evidence',current_setting('d0.evidence')::jsonb,current_setting('d0.verified')::jsonb)#>'{card,projectId}',
 'null'::jsonb,'evidence receipt replay uses the host audience, not its human read delegate');
rollback to evidence_projection;
select throws_ok(format('select atum.company_host_project_bind(%L,%L,%L,1,%L)',current_setting('d0.company'),current_setting('d0.project'),current_setting('d0.agent'),
 '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true}'),'P0001','matrix_denied','restricted project cannot be moved into a company-common home');
insert into atum_private.company_project_members values(current_setting('d0.company')::uuid,current_setting('d0.project')::uuid,current_setting('d0.member')::uuid);
update atum_private.company_channel_rooms room set reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
 reconciled_members=atum_private.company_channel_expected_members(room.company,room.channel),reconciled_exclusions=atum_private.company_channel_expected_exclusions(room.company,room.channel)
 from atum_private.company_workspaces w,atum_private.company_channels ch where room.company=current_setting('d0.company')::uuid and w.principal=room.company and ch.id=room.channel;
select atum.company_host_project_bind(current_setting('d0.company')::uuid,current_setting('d0.project')::uuid,current_setting('d0.agent')::uuid,
 (select assignment_epoch from atum_private.company_project_readers where company=current_setting('d0.company')::uuid and project=current_setting('d0.project')::uuid),
 '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true}');
select throws_ok(format('update atum_private.company_project_readers set lease_holder=gen_random_uuid(),lease_token=repeat(''x'',32),lease_acquired=clock_timestamp(),lease_expires=clock_timestamp()+interval ''1 minute'' where company=%L and project=%L',current_setting('d0.company'),current_setting('d0.project')),
 'P0001','matrix_denied','moved project cannot reacquire an old controller lease');
select set_config('d0.work',(pg_temp.run('project.work','{"cursor":null}')#>'{items,0}')::text,true);
select set_config('d0.snapshot_input',(current_setting('d0.work')::jsonb-'sources'-'boardRevision'-'projectionRevision'||jsonb_build_object('schemaVersion',4))::text,true);
select set_config('d0.snapshot',pg_temp.run('project.snapshot',current_setting('d0.snapshot_input')::jsonb)::text,true);
select ok(current_setting('d0.snapshot')::jsonb ? 'acceptedTasks','native project snapshot preserves authoritative tasks');
select set_config('d0.checkpoint_input',(current_setting('d0.snapshot_input')::jsonb||jsonb_build_object('sourceId',current_setting('d0.work')::jsonb#>>'{sources,0,sourceId}',
 'sourceEpoch',1))::text,true);
select is(pg_temp.run('project.checkpoint',current_setting('d0.checkpoint_input')::jsonb)->>'state','unavailable','unknown server checkpoint is explicit, not caught-up');
select atum.company_host_checkpoint('d0-company-runtime',pg_temp.req('project.checkpoint',current_setting('d0.checkpoint_input')::jsonb),
 jsonb_build_object('observedStreamPosition',1,'factsStreamPosition',1,'observedAt',clock_timestamp(),'checkpointValidUntil',clock_timestamp()+interval '4 minutes',
   'syncTokenDigest',repeat('3',64),'provenance','matrix_sync'));
select is(pg_temp.run('project.checkpoint',current_setting('d0.checkpoint_input')::jsonb)->>'state','caught_up','trusted Shell checkpoint uses existing platform store');
select set_config('d0.receipt',(current_setting('d0.checkpoint_input')::jsonb-'executorId'||jsonb_build_object('operation','commit_receipt','kind','channel',
 'roomId',(select room from atum_private.company_channel_rooms where channel=current_setting('d0.channel')::uuid),'throughEventId','$d0-source','policyWitness',repeat('b',64),
 'observedStreamPosition',1,'factsStreamPosition',1,'observedAt',clock_timestamp(),'checkpointValidUntil',clock_timestamp()+interval '4 minutes'))::text,true);
select is(pg_temp.run('project.receipt',current_setting('d0.receipt')::jsonb)->>'recorded','true','lease-free native source receipt is recorded');
select set_config('d0.summary',(current_setting('d0.snapshot_input')::jsonb-'executorId'||jsonb_build_object('operation','commit_summary',
 'boardRevision',current_setting('d0.snapshot')::jsonb->'boardRevision','projectionRevision',current_setting('d0.snapshot')::jsonb->'projectionRevision',
 'cardRevisionDigest',current_setting('d0.snapshot')::jsonb->'cardRevisionDigest','acceptedTasks',current_setting('d0.snapshot')::jsonb->'acceptedTasks',
 'suggestedTasks',current_setting('d0.snapshot')::jsonb->'suggestedTasks','observedAt',clock_timestamp(),'goal',jsonb_build_object('displayName','D0 project','text',null,'citation',null),
 'decisions','[]'::jsonb,'openQuestions','[]'::jsonb,'fileNotes','[]'::jsonb,'gaps','[]'::jsonb))::text,true);
select set_config('d0.summary',jsonb_set(current_setting('d0.summary')::jsonb,'{evidenceDigest}',to_jsonb(encode(sha256(convert_to(jsonb_build_object('goal',current_setting('d0.summary')::jsonb->'goal',
 'decisions','[]'::jsonb,'openQuestions','[]'::jsonb,'fileNotes','[]'::jsonb)::text,'UTF8')),'hex')))::text,true);
select is(pg_temp.run('project.summary',current_setting('d0.summary')::jsonb)->>'accepted','true','real native project publication without a reader lease');
select throws_ok(format('select pg_temp.run(%L,%L)','project.summary',jsonb_set(current_setting('d0.summary')::jsonb,'{evidenceDigest}',to_jsonb(repeat('0',64)))),
 'P0001','matrix_denied','wrong summary evidence digest refused');
select throws_ok(format('select pg_temp.run(%L,%L)','project.summary',jsonb_set(current_setting('d0.summary')::jsonb,'{boardRevision}','999'::jsonb)),
 'P0001','matrix_denied','stale summary board vector refused');
select ok(not exists(select 1 from atum_private.company_project_readers where company=current_setting('d0.company')::uuid and lease_token is not null),
 'publication did not resurrect a reader execution lease');

-- Native file contracts and provider observations; no bytes/API call occurs.
insert into atum_private.company_drive_spaces(company,state,desired_generation,reconciled_generation,space_id,root_resource,quota_bytes,reconciled_members)
 values(current_setting('d0.company')::uuid,'active',1,1,'d0-space',
 jsonb_build_object('storage','opencloud','space','d0-space','opaque','root'),1048576,
 array[current_setting('d0.owner')::uuid,current_setting('d0.member')::uuid]);
insert into atum_private.company_drive_files_v12(company,audience_kind,audience_target,channel_visibility,uploader,uploader_epoch,reserve_request,reserve_hash,
 name,content_type,byte_size,sha256,audience_generation,state,resource,etag,ready_at)
 select current_setting('d0.company')::uuid,'channel',current_setting('d0.channel')::uuid,'public',current_setting('d0.owner')::uuid,
 (select admission_epoch from atum_private.company_memberships where company=current_setting('d0.company')::uuid and member=current_setting('d0.owner')::uuid),
 gen_random_uuid(),repeat('4',64),'d0.txt','text/plain',4,repeat('5',64),1,'ready',jsonb_build_object('storage','opencloud','space','d0-space','opaque','d0-file'),'d0-etag',clock_timestamp();
select set_config('d0.file_input',(select jsonb_build_object('file',atum_private.company_drive_file_ref_v12(f),'audienceGeneration',f.audience_generation,
 'viewerAdmissionEpoch',f.uploader_epoch)::text from atum_private.company_drive_files_v12 f where company=current_setting('d0.company')::uuid and name='d0.txt'),true);
select is(pg_temp.run('files.status',current_setting('d0.file_input')::jsonb)->>'status','ready','host file status uses native audience/revision authority');
select set_config('d0.download',pg_temp.run('files.download',current_setting('d0.file_input')::jsonb||jsonb_build_object('requestId',gen_random_uuid()))::text,true);
select ok(current_setting('d0.download')::jsonb ? 'downloadGrantId','native scoped download grant, not a byte proxy');
select throws_ok(format('select pg_temp.run(%L,%L)','files.status',jsonb_set(current_setting('d0.file_input')::jsonb,'{file,sha256}',to_jsonb(repeat('0',64)))),
 'PT409','target_mismatch','a forged immutable file revision/hash is refused');
select set_config('d0.preview_input',(current_setting('d0.file_input')::jsonb||jsonb_build_object('requestId',gen_random_uuid(),'transformVersion',1))::text,true);
select is(pg_temp.run('files.preview',current_setting('d0.preview_input')::jsonb)->>'_error','preview_unavailable','pending provider preview is explicit unavailable');
select atum.company_drive_file_preview_settle_v12(p.id,p.scope_digest,'text/plain',4) from atum_private.company_drive_file_previews_v12 p
 where file=(current_setting('d0.file_input')::jsonb#>>'{file,file_id}')::uuid;
select ok(pg_temp.run('files.preview',current_setting('d0.preview_input')::jsonb) ? 'previewId','ready native preview retains the same request receipt');

-- Reminder work/ACK uses the existing platform occurrence and additive native
-- ACK generation. A fixture accepted human card creates actual native due work.
select atum.company_board_command_v11(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,
 jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','accept','cardId',current_setting('d0.card'),'expectedCardRevision',1,'status','to_do'));
select throws_ok(format('select pg_temp.run(%L,%L,%L)','board.evidence',
 current_setting('d0.evidence')::jsonb||jsonb_build_object('requestId',gen_random_uuid(),'cardId',current_setting('d0.card'),'expectedCardRevision',2),
 current_setting('d0.verified')),'P0001','matrix_denied','ambiguous CoS evidence cannot downgrade an accepted human status');
select atum.company_board_command_v11(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,
 jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','patch','cardId',current_setting('d0.card'),'expectedCardRevision',2,
 'patch',jsonb_build_object('owners',jsonb_build_array(atum_private.company_member_ref(current_setting('d0.company')::uuid,current_setting('d0.owner')::uuid)),
 'primaryOwner',atum_private.company_member_ref(current_setting('d0.company')::uuid,current_setting('d0.owner')::uuid),'participants','[]'::jsonb,
 'due',jsonb_build_object('kind','instant','at','2026-11-10T02:00:00Z','timeZone','Asia/Ho_Chi_Minh','originalText','Tuesday at 9'))));
create or replace function atum_private.company_host_now() returns timestamptz language sql as $$select '2026-11-14T08:00:00Z'::timestamptz$$;
select is(jsonb_array_length(pg_temp.run('reminders.work','{"cursor":null}')->'items'),0,'weekend native reminder work is deferred, not sent or permanently suppressed');
create or replace function atum_private.company_host_now() returns timestamptz language sql as $$select '2026-11-13T08:00:00Z'::timestamptz$$;
select set_config('d0.reminder',(pg_temp.run('reminders.work','{"cursor":null}')#>'{items,0}')::text,true);
select ok(current_setting('d0.reminder')::jsonb ? 'claimGeneration','native reminder work supplies its exact ACK generation');
select is(current_setting('d0.reminder')::jsonb->>'transactionId','atum-board-reminder-'||(current_setting('d0.reminder')::jsonb->>'occurrenceId'),'native reminder stable send identity');
select set_config('d0.reminder_ack',jsonb_build_object('schemaVersion',1,'occurrenceId',current_setting('d0.reminder')::jsonb->'occurrenceId',
 'cardId',current_setting('d0.reminder')::jsonb->'cardId','cardRevision',current_setting('d0.reminder')::jsonb->'cardRevision',
 'reminderKind',current_setting('d0.reminder')::jsonb->'reminderKind','claimGeneration',current_setting('d0.reminder')::jsonb->'claimGeneration',
 'claimHolderId',current_setting('d0.reminder')::jsonb#>'{claim,holderId}','claimToken',current_setting('d0.reminder')::jsonb#>'{claim,leaseToken}',
 'outcome','published','publishedEvent','$d0-reminder-observed')::text,true);
savepoint recipient_change;
delete from atum_private.company_board_card_members where company=current_setting('d0.company')::uuid and card=current_setting('d0.card')::uuid;
select throws_ok(format('select pg_temp.run(%L,%L)','reminders.commit',current_setting('d0.reminder_ack')),
 'P0001','matrix_denied','ownership/recipient changes supersede an old pending reminder');
rollback to recipient_change;
savepoint outside_window;
create or replace function atum_private.company_host_now() returns timestamptz language sql as $$select '2026-11-14T08:00:00Z'::timestamptz$$;
select throws_ok(format('select pg_temp.run(%L,%L)','reminders.commit',current_setting('d0.reminder_ack')),
 'P0001','matrix_denied','publication must still be inside the native business-day window');
rollback to outside_window;
select is(pg_temp.run('reminders.commit',current_setting('d0.reminder_ack')::jsonb)->>'recorded','true','observed native reminder event commits platform receipt');
select is(pg_temp.run('reminders.commit',current_setting('d0.reminder_ack')::jsonb)->>'recorded','true','lost reminder ACK replays the same native receipt');

select set_config('d0.welcome',(pg_temp.run('welcome.work','{"cursor":null}')#>'{items,0}')::text,true);
select ok(current_setting('d0.welcome')::jsonb ? 'transactionId','native welcome work retains server transaction/body/locale/room');
select set_config('d0.welcome_ack',jsonb_build_object('schemaVersion',1,'intentId',current_setting('d0.welcome')::jsonb->'intentId',
 'transactionId',current_setting('d0.welcome')::jsonb->'transactionId','roomId',current_setting('d0.welcome')::jsonb->'roomId','eventId','$d0-welcome-observed')::text,true);
select throws_ok(format('select pg_temp.run(%L,%L)','welcome.commit',jsonb_set(current_setting('d0.welcome_ack')::jsonb,'{roomId}',to_jsonb('!wrong:company-host.invalid'::text))),
 'P0001','matrix_denied','welcome cannot acknowledge another room');
select is(pg_temp.run('welcome.commit',current_setting('d0.welcome_ack')::jsonb)->>'state','published','exact observed welcome ACK commits native intent');
select is(pg_temp.run('welcome.commit',current_setting('d0.welcome_ack')::jsonb)->>'duplicate','true','lost welcome ACK retains the same native receipt');

-- Restricted channel/card/file metadata never rides on the shared CoS's human
-- owner's wider admission. An admitted private pair keeps its own member view.
select set_config('d0.private_channel',gen_random_uuid()::text,true);
insert into atum_private.company_channels(id,company,display_name,visibility,state,created_by)
 values(current_setting('d0.private_channel')::uuid,current_setting('d0.company')::uuid,'D0 private channel','private','active',current_setting('d0.owner')::uuid);
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
 values(current_setting('d0.company')::uuid,current_setting('d0.private_channel')::uuid,current_setting('d0.owner')::uuid,1,1,'active')
 on conflict(company,channel,member) do update set state='active',revoke_reason=null;
select set_config('d0.canary_card',gen_random_uuid()::text,true);
select atum.company_board_command_v11(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,
 jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','create','cardId',current_setting('d0.canary_card'),'title','D0PRIVATECANARY'));
update atum_private.company_board_cards set publication_kind='channel',publication_channel=current_setting('d0.private_channel')::uuid,
 publication_admission_generation=1,publication_scope_digest=repeat('6',64),conversation_thread='$private-source'
 where company=current_setting('d0.company')::uuid and id=current_setting('d0.canary_card')::uuid;
select is(atum.company_board_card_read_v11(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,current_setting('d0.canary_card')::uuid)->>'title',
 'D0PRIVATECANARY','fixture human owner has private-channel board admission');
select throws_ok(format('select pg_temp.run(%L,%L)','board.card',jsonb_build_object('cardId',current_setting('d0.canary_card'))),
 'P0001','matrix_not_found','shared company service does not inherit owner private-channel cards');
select ok(position('D0PRIVATECANARY' in pg_temp.run('board.list','{"schemaVersion":1,"cursor":null,"projectId":null,"ownerMemberRef":null,"due":"all","includeArchived":false,"priority":null,"limit":100}')::text)=0,
 'board list filters private card data before paging');
select is(jsonb_array_length(pg_temp.run('board.search','{"schemaVersion":1,"query":"D0PRIVATECANARY","cursor":null,"limit":25,"fields":["title","description","checklist_text"],"projectId":null,"ownerMemberRef":null,"due":"all","priority":null,"includeArchived":false}')->'results'),0,
 'private search hits and their count are not exposed to company-common work');
insert into atum_private.company_drive_files_v12(company,audience_kind,audience_target,channel_visibility,uploader,uploader_epoch,reserve_request,reserve_hash,
 name,content_type,byte_size,sha256,audience_generation,state,resource,etag,ready_at)
 values(current_setting('d0.company')::uuid,'channel',current_setting('d0.private_channel')::uuid,'private',current_setting('d0.owner')::uuid,1,
 gen_random_uuid(),repeat('7',64),'D0PRIVATEFILE.txt','text/plain',4,repeat('8',64),1,'ready',jsonb_build_object('storage','opencloud','space','d0-space','opaque','private-file'),'private-etag',clock_timestamp());
select set_config('d0.private_file_input',(select jsonb_build_object('file',atum_private.company_drive_file_ref_v12(f),'audienceGeneration',1,'viewerAdmissionEpoch',1)::text
 from atum_private.company_drive_files_v12 f where company=current_setting('d0.company')::uuid and name='D0PRIVATEFILE.txt'),true);
select is(atum.company_drive_file_status_v12(current_setting('d0.owner')::uuid,current_setting('d0.private_file_input')::jsonb)->>'status','ready','fixture owner can read private file metadata');
select throws_ok(format('select pg_temp.run(%L,%L)','files.status',current_setting('d0.private_file_input')),'P0001','matrix_denied','shared company service cannot borrow owner private file admission');
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
 values(current_setting('d0.company')::uuid,current_setting('d0.private_channel')::uuid,current_setting('d0.member')::uuid,1,1,'active')
 on conflict(company,channel,member) do update set state='active',revoke_reason=null;
select is(atum.company_host_execute('d0-pair-runtime',pg_temp.req('files.status',current_setting('d0.private_file_input')::jsonb)
 ||jsonb_build_object('binding',atum.company_host_binding('d0-pair-runtime'),'source',jsonb_build_object('kind','owner_turn','room','!d0pair:company-host.invalid','event','$member')),null)->>'status',
 'ready','member pair may read its own current private-channel admission, not another pair');

select * from finish();
rollback;
