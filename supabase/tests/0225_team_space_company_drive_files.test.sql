begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok((select count(*)=4 and bool_and(c.relrowsecurity
    and not has_table_privilege('service_role',c.oid,'SELECT,INSERT,UPDATE,DELETE')
    and not has_table_privilege('authenticated',c.oid,'SELECT,INSERT,UPDATE,DELETE')
    and not has_table_privilege('anon',c.oid,'SELECT,INSERT,UPDATE,DELETE')
    and not has_table_privilege('atum_drive_ingress',c.oid,'SELECT,INSERT,UPDATE,DELETE'))
  from pg_class c join pg_namespace n on n.oid=c.relnamespace
  where n.nspname='atum_private' and c.relkind='r' and c.relname in
    ('company_drive_spaces','company_drive_space_outbox','company_drive_files','company_drive_file_grants')),
  'company Space, outbox, file and grant state remain private under RLS');
select ok((select count(*)=7 and bool_and(has_function_privilege('service_role',f,'EXECUTE')
    and not has_function_privilege('authenticated',f,'EXECUTE')
    and not has_function_privilege('anon',f,'EXECUTE'))
  from unnest(array[
    'atum.company_drive_space_claim()',
    'atum.company_drive_space_guard(uuid,uuid)',
    'atum.company_drive_space_settle(uuid,uuid,text,text,text,jsonb,bigint,uuid[])',
    'atum.company_drive_file_reserve(uuid,uuid,uuid,jsonb,text)',
    'atum.company_drive_file_status(uuid,uuid,uuid,uuid)',
    'atum.company_drive_file_publish(uuid,uuid,uuid,uuid,jsonb)',
    'atum.company_drive_file_download_grant(uuid,uuid,uuid,uuid,integer,text)'
  ]) f), 'only the seven service APIs expose company Drive authority');
select ok(not has_function_privilege('atum_drive_ingress','atum.company_drive_file_ingress_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.company_drive_file_ingress_settle(text,uuid,text,jsonb,text,integer,text,text)','EXECUTE')
  and has_function_privilege('service_role','atum.company_drive_file_ingress_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.company_drive_file_ingress_check(text,uuid,text)','EXECUTE'),
  'only the private provider receives exact ingress check and settle');
select ok(not has_function_privilege('service_role','atum_private.company_drive_authority(uuid,uuid,uuid,boolean)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum_private.company_drive_issue_file_grant(uuid,uuid,text,text)','EXECUTE'),
  'private authority and grant helpers are not independent capabilities');

select set_config('cdf.issuer','https://company-drive-tap.invalid/'||gen_random_uuid(),true);
select set_config('cdf.owner_subject','owner'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('cdf.member_subject','member'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('cdf.outsider_subject','outsider'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('cdf.owner',atum.matrix_resolve_principal(current_setting('cdf.issuer'),current_setting('cdf.owner_subject'))->>'principal',true);
select set_config('cdf.member',atum.matrix_resolve_principal(current_setting('cdf.issuer'),current_setting('cdf.member_subject'))->>'principal',true);
select set_config('cdf.outsider',atum.matrix_resolve_principal(current_setting('cdf.issuer'),current_setting('cdf.outsider_subject'))->>'principal',true);
select set_config('cdf.company',(atum.company_workspace_command(current_setting('cdf.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Company Drive TAP'))#>>'{company,id}'),true);
select set_config('cdf.channel',(atum.company_channel_command(current_setting('cdf.owner')::uuid,'create',
  current_setting('cdf.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'displayName','General'))
  #>>'{channel,id}'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('cdf.owner'),'invite',
  current_setting('cdf.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('cdf.member'),'role','member')::text),'owner invites a second member');
select set_config('cdf.invitation',atum.company_workspace_command(current_setting('cdf.member')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('cdf.member'),'accept',
  current_setting('cdf.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('cdf.invitation'))::text),'second member accepts');
-- 1.4: company membership admits only to #general, and file access follows channel admission, so
-- from 0278 the second member joins this public channel before they are part of its audience.
-- Before 0278 the channel is company-wide; the harness runs this suite on both sides of 0278 (its
-- inherited rollback stack peels Team Space), so the join happens only where it exists.
do $join$ begin
  if to_regprocedure('atum.company_channel_command_v14(uuid,uuid,uuid,jsonb)') is not null then
    perform atum.company_channel_command_v14(current_setting('cdf.member')::uuid,current_setting('cdf.company')::uuid,
      current_setting('cdf.channel')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'operation','join',
      'expectedChannelGeneration',(select generation from atum_private.company_channels
        where id=current_setting('cdf.channel')::uuid)));
  end if;
end $join$;

select set_config('cdf.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('cdf.controller')::uuid);
select set_config('cdf.manager',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('cdf.manager')::uuid,'agent');
insert into atum_private.company_channel_manager(
  principal,controller,issuer,mas_user,matrix_user,session_state,session_id,session_expires,trust
) values(current_setting('cdf.manager')::uuid,current_setting('cdf.controller')::uuid,current_setting('cdf.issuer'),
  'COMPANYDRIVEMANAGER','@company-drive-manager:matrix.invalid','active','COMPANYDRIVESESSION',
  clock_timestamp()+interval '1 hour','active');
update atum_private.company_channels set state='active'
  where company=current_setting('cdf.company')::uuid and id=current_setting('cdf.channel')::uuid;
update atum_private.company_channel_rooms r set create_attempted=true,room='!company-drive:matrix.invalid',
  room_digest=repeat('a',64),policy_witness=repeat('b',64),
  reconciled_authority_generation=w.generation,reconciled_channel_generation=c.generation,
  reconciled_manager_epoch=1,reconciled_channel_state='active',
  reconciled_members=(select array_agg(m.member order by m.member) from atum_private.company_memberships m
    where m.company=r.company and m.state='active'),reconciled_exclusions='{}'
  from atum_private.company_workspaces w,atum_private.company_channels c
  where r.company=current_setting('cdf.company')::uuid and r.channel=current_setting('cdf.channel')::uuid
    and w.principal=r.company and c.company=r.company and c.id=r.channel;
select is(atum_private.company_channel_projection(current_setting('cdf.owner')::uuid,current_setting('cdf.company')::uuid,
  current_setting('cdf.channel')::uuid)#>>'{room,state}','ready','fixture channel is ready through the real projection');

select set_config('cdf.request',gen_random_uuid()::text,true);
select set_config('cdf.reserve_input',jsonb_build_object('requestId',current_setting('cdf.request')::uuid,
  'name','brief.pdf','contentType','application/pdf','size',12,'sha256',repeat('a',64))::text,true);
select is(atum.company_drive_file_reserve(current_setting('cdf.owner')::uuid,current_setting('cdf.company')::uuid,
  current_setting('cdf.channel')::uuid,current_setting('cdf.reserve_input')::jsonb,repeat('1',64))->>'state',
  'space_preparing','first reserve durably requests a company Space instead of inventing storage');
select is((select count(*)::text from atum_private.company_drive_spaces where company=current_setting('cdf.company')::uuid),'1',
  'one private company Space binding is retained');
select is((select count(*)::text from atum_private.company_drive_space_outbox where company=current_setting('cdf.company')::uuid),'1',
  'one provider work item is retained');
select set_config('cdf.claim',atum.company_drive_space_claim()::text,true);
select is(current_setting('cdf.claim')::jsonb->>'action','provision','the first provider work is project-Space provisioning');
select is(current_setting('cdf.claim')::jsonb->>'spaceAlias','project/atum-company-'||current_setting('cdf.company'),
  'provider work carries one deterministic immutable alias');
select ok(atum.company_drive_space_guard((current_setting('cdf.claim')::jsonb->>'id')::uuid,
  (current_setting('cdf.claim')::jsonb->>'leaseToken')::uuid) is not null,'live provider lease rechecks current authority');
select is(atum.company_drive_space_settle((current_setting('cdf.claim')::jsonb->>'id')::uuid,gen_random_uuid(),
  'complete',null,'storage$space',jsonb_build_object('storage','storage','space','space','opaque','space'),33554432,'{}'),false,
  'fabricated provider lease cannot publish a Space');
select is(atum.company_drive_space_settle((current_setting('cdf.claim')::jsonb->>'id')::uuid,
  (current_setting('cdf.claim')::jsonb->>'leaseToken')::uuid,'complete',null,'storage$space',
  jsonb_build_object('storage','storage','space','space','opaque','space'),33554432,'{}'),true,
  'exact provider read-back activates the company Space');
select is((select state from atum_private.company_drive_spaces where company=current_setting('cdf.company')::uuid),'active',
  'Space becomes active only after settle');

select set_config('cdf.reserved',atum.company_drive_file_reserve(current_setting('cdf.owner')::uuid,
  current_setting('cdf.company')::uuid,current_setting('cdf.channel')::uuid,
  current_setting('cdf.reserve_input')::jsonb,repeat('2',64))::text,true);
select is(current_setting('cdf.reserved')::jsonb->>'state','reserved','active Space admits one bounded upload');
select set_config('cdf.file',current_setting('cdf.reserved')::jsonb#>>'{file,file_id}',true);
select is((atum.company_drive_file_reserve(current_setting('cdf.owner')::uuid,current_setting('cdf.company')::uuid,
  current_setting('cdf.channel')::uuid,current_setting('cdf.reserve_input')::jsonb,repeat('3',64))#>>'{file,file_id}'),
  current_setting('cdf.file'),'reserve replay returns the same file and may rotate only its short grant');
select throws_ok(format('select atum.company_drive_file_reserve(%L,%L,%L,%L,%L)',current_setting('cdf.owner'),
  current_setting('cdf.company'),current_setting('cdf.channel'),
  (current_setting('cdf.reserve_input')::jsonb||'{"name":"changed.pdf"}')::text,repeat('4',64)),
  'PT409','matrix_conflict','changed request replay cannot redirect the file');
select throws_ok(format('select atum.company_drive_file_reserve(%L,%L,%L,%L,%L)',current_setting('cdf.outsider'),
  current_setting('cdf.company'),current_setting('cdf.channel'),current_setting('cdf.reserve_input'),repeat('5',64)),
  'P0001','matrix_denied','outsider cannot reserve company bytes');
select throws_ok(format('select atum.company_drive_file_reserve(%L,%L,%L,%L,null)',current_setting('cdf.owner'),
  current_setting('cdf.company'),current_setting('cdf.channel'),current_setting('cdf.reserve_input')),
  'P0001','matrix_invalid','null token digest is a closed invalid request');

select set_config('cdf.upload_auth',atum.company_drive_file_ingress_check(repeat('2',64),
  current_setting('cdf.file')::uuid,'upload')::text,true);
select is(current_setting('cdf.upload_auth')::jsonb->>'targetPath',
  'Attachments/'||current_setting('cdf.channel')||'/'||current_setting('cdf.file'),
  'ingress receives only the exact immutable company path');
select is(current_setting('cdf.upload_auth')::jsonb->>'spaceId','storage$space','ingress receives the bound Space');
select throws_ok(format('select atum.company_drive_file_ingress_check(%L,%L,%L)',repeat('9',64),
  current_setting('cdf.file'),'upload'),'P0001','matrix_denied','unknown ingress token grants nothing');
select throws_ok(format('select atum.company_drive_file_ingress_settle(%L,%L,%L,%L,%L,%L,%L,%L)',repeat('2',64),
  current_setting('cdf.file'),'ready',jsonb_build_object('storage','storage','space','space','opaque','file')::text,
  '"etag"',12,'application/pdf',repeat('b',64)),'P0001','matrix_invalid',
  'ingress cannot settle bytes whose observed hash differs');
select is(atum.company_drive_file_ingress_settle(repeat('2',64),current_setting('cdf.file')::uuid,'ready',
  jsonb_build_object('storage','storage','space','space','opaque','file'),'"etag"',12,'application/pdf',repeat('a',64))->>'state',
  'ready','exact observed bytes become ready');
select throws_ok(format('select atum.company_drive_file_ingress_settle(%L,%L,%L,%L,%L,%L,%L,%L)',repeat('2',64),
  current_setting('cdf.file'),'ready',jsonb_build_object('storage','storage','space','space','opaque','other')::text,
  '"other"',12,'application/pdf',repeat('a',64)),'PT409','matrix_conflict',
  'a settled provider revision cannot replay with different observed custody');
select is(atum.company_drive_file_status(current_setting('cdf.owner')::uuid,current_setting('cdf.company')::uuid,
  current_setting('cdf.channel')::uuid,current_setting('cdf.request')::uuid)->>'state','ready',
  'uploader recovers ready state by the durable request UUID');

select set_config('cdf.publish',jsonb_build_object('requestId',current_setting('cdf.request')::uuid,'fileId',
  current_setting('cdf.file')::uuid,'revision',1,'roomId','!company-drive:matrix.invalid',
  'eventId','$company-file','matrixTransactionId','atum-cf-'||current_setting('cdf.request'))::text,true);
select throws_ok(format('select atum.company_drive_file_publish(%L,%L,%L,%L,%L)',current_setting('cdf.owner'),
  current_setting('cdf.company'),current_setting('cdf.channel'),current_setting('cdf.file'),
  (current_setting('cdf.publish')::jsonb||'{"roomId":"!forged:matrix.invalid"}')::text),
  'P0001','matrix_denied','client cannot bind a file to a different room');
select is(atum.company_drive_file_publish(current_setting('cdf.owner')::uuid,current_setting('cdf.company')::uuid,
  current_setting('cdf.channel')::uuid,current_setting('cdf.file')::uuid,current_setting('cdf.publish')::jsonb)->>'state',
  'published','ready file binds to one acknowledged Matrix event');
select is(atum.company_drive_file_publish(current_setting('cdf.owner')::uuid,current_setting('cdf.company')::uuid,
  current_setting('cdf.channel')::uuid,current_setting('cdf.file')::uuid,current_setting('cdf.publish')::jsonb)#>>'{file,file_id}',
  current_setting('cdf.file'),'exact publish replay is idempotent');
select throws_ok(format('select atum.company_drive_file_publish(%L,%L,%L,%L,%L)',current_setting('cdf.owner'),
  current_setting('cdf.company'),current_setting('cdf.channel'),current_setting('cdf.file'),
  (current_setting('cdf.publish')::jsonb||'{"eventId":"$other"}')::text),
  'PT409','matrix_conflict','published event identity is immutable');

select is(atum.company_drive_file_download_grant(current_setting('cdf.member')::uuid,current_setting('cdf.company')::uuid,
  current_setting('cdf.channel')::uuid,current_setting('cdf.file')::uuid,1,repeat('d',64))->>'state','ready',
  'current second member receives a short exact download grant');
select is(atum.company_drive_file_ingress_check(repeat('d',64),current_setting('cdf.file')::uuid,'download')->>'etag','"etag"',
  'ingress rechecks the member and returns the pinned provider revision');

select set_config('cdf.removed_request',gen_random_uuid()::text,true);
select set_config('cdf.removed_input',(current_setting('cdf.reserve_input')::jsonb||jsonb_build_object(
  'requestId',current_setting('cdf.removed_request')::uuid,'name','removed.pdf'))::text,true);
select set_config('cdf.removed_reserved',atum.company_drive_file_reserve(current_setting('cdf.member')::uuid,
  current_setting('cdf.company')::uuid,current_setting('cdf.channel')::uuid,
  current_setting('cdf.removed_input')::jsonb,repeat('7',64))::text,true);
select set_config('cdf.removed_file',current_setting('cdf.removed_reserved')::jsonb#>>'{file,file_id}',true);
select is(atum.company_drive_file_ingress_check(repeat('7',64),current_setting('cdf.removed_file')::uuid,'upload')->>'operation',
  'upload','member upload is admitted only while membership is live');

select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('cdf.owner'),'remove-member',
  current_setting('cdf.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('cdf.member'))::text),'offboarding enters revocation');
select throws_ok(format('select atum.company_drive_file_ingress_settle(%L,%L,%L)',repeat('7',64),
  current_setting('cdf.removed_file'),'unknown'),'P0001','matrix_denied',
  'an upload admitted before removal cannot settle after membership is revoked');
select throws_ok(format('select atum.company_drive_file_ingress_check(%L,%L,%L)',repeat('d',64),
  current_setting('cdf.file'),'download'),'P0001','matrix_denied',
  'a previously issued token is denied immediately after SQL revocation');
select is((select state from atum_private.company_drive_spaces where company=current_setting('cdf.company')::uuid),
  'reconciling','backend membership reconciliation is explicit');

update atum_private.company_channel_rooms r set
  reconciled_authority_generation=w.generation,reconciled_channel_generation=c.generation,
  reconciled_channel_state=c.state,reconciled_members=array[current_setting('cdf.owner')::uuid],
  reconciled_exclusions=array[current_setting('cdf.member')::uuid]
  from atum_private.company_workspaces w,atum_private.company_channels c
  where r.company=current_setting('cdf.company')::uuid and r.channel=current_setting('cdf.channel')::uuid
    and w.principal=r.company and c.company=r.company and c.id=r.channel;
select set_config('cdf.reconcile_claim',atum.company_drive_space_claim()::text,true);
select is(current_setting('cdf.reconcile_claim')::jsonb->>'action','reconcile','offboarding queues one Space roster reconciliation');
select is(atum.company_drive_space_settle((current_setting('cdf.reconcile_claim')::jsonb->>'id')::uuid,
  (current_setting('cdf.reconcile_claim')::jsonb->>'leaseToken')::uuid,'complete',null,'storage$space',
  jsonb_build_object('storage','storage','space','space','opaque','space'),33554432,'{}'),true,
  'provider-confirmed roster restores the Space to active');
select is(atum.company_drive_file_download_grant(current_setting('cdf.owner')::uuid,current_setting('cdf.company')::uuid,
  current_setting('cdf.channel')::uuid,current_setting('cdf.file')::uuid,1,repeat('e',64))->>'state','ready',
  'remaining member retains the company file after uploader-independent reconciliation');

select set_config('cdf.archive_request',gen_random_uuid()::text,true);
select is(atum.company_channel_command(current_setting('cdf.owner')::uuid,'archive',current_setting('cdf.company')::uuid,
  current_setting('cdf.channel')::uuid,jsonb_build_object('requestId',current_setting('cdf.archive_request')::uuid))#>>'{channel,state}',
  'archived','admin archives the channel');
update atum_private.company_channel_rooms r set
  reconciled_authority_generation=w.generation,reconciled_channel_generation=c.generation,
  reconciled_channel_state='archived',reconciled_members=array[current_setting('cdf.owner')::uuid],
  reconciled_exclusions=array[current_setting('cdf.member')::uuid]
  from atum_private.company_workspaces w,atum_private.company_channels c
  where r.company=current_setting('cdf.company')::uuid and r.channel=current_setting('cdf.channel')::uuid
    and w.principal=r.company and c.company=r.company and c.id=r.channel;
select is(atum.company_drive_file_download_grant(current_setting('cdf.owner')::uuid,current_setting('cdf.company')::uuid,
  current_setting('cdf.channel')::uuid,current_setting('cdf.file')::uuid,1,repeat('f',64))->>'state','ready',
  'current member may read an archived channel file');
select throws_ok(format('select atum.company_drive_file_reserve(%L,%L,%L,%L,%L)',current_setting('cdf.owner'),
  current_setting('cdf.company'),current_setting('cdf.channel'),
  (current_setting('cdf.reserve_input')::jsonb||jsonb_build_object('requestId',gen_random_uuid()))::text,repeat('6',64)),
  'P0001','matrix_denied','archived channel refuses new file writes at the authority boundary');

select * from finish();
rollback;
