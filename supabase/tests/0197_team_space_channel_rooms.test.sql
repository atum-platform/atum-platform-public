begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok((select count(*)=3 and bool_and(c.relrowsecurity
    and not has_table_privilege('service_role',c.oid,'SELECT,INSERT,UPDATE,DELETE')
    and not has_table_privilege('authenticated',c.oid,'SELECT,INSERT,UPDATE,DELETE')
    and not has_table_privilege('anon',c.oid,'SELECT,INSERT,UPDATE,DELETE')
    and not has_table_privilege('ledger_service',c.oid,'SELECT,INSERT,UPDATE,DELETE'))
  from pg_class c join pg_namespace n on n.oid=c.relnamespace
  where n.nspname='atum_private' and c.relkind='r' and c.relname in
    ('company_channel_manager','company_channel_manager_custody','company_channel_rooms')),
  'manager, custody, and room-attempt state remain private under RLS');
select ok((select count(*)=6 and bool_and(has_function_privilege('service_role',f,'EXECUTE')
    and not has_function_privilege('authenticated',f,'EXECUTE')
    and not has_function_privilege('anon',f,'EXECUTE'))
  from unnest(array[
    'atum.company_channel_manager_assign(uuid,text,text,text,text)',
    'atum.company_channel_manager_assignment(uuid,text)',
    'atum.company_channel_manager_controller(uuid,text,uuid,jsonb)',
    'atum.company_channel_work(uuid,text,bigint,uuid,uuid)',
    'atum.company_channel_room_controller(uuid,text,uuid,uuid,jsonb)',
    'atum.company_member_removal_complete(uuid,text,uuid,uuid)'
  ]) f), 'only service-role controller APIs expose the T1 authority');
select ok(not has_function_privilege('service_role',
  'atum_private.company_channel_context(uuid,text,uuid,uuid)','EXECUTE')
  and not has_function_privilege('service_role',
  'atum_private.company_channel_manager_assert_term(uuid,text,uuid,uuid,text,bigint)','EXECUTE'),
  'private context and lease-fence helpers are not independent capabilities');

select set_config('tcr.issuer','https://team-channel-room-tap.invalid/'||gen_random_uuid(),true);
select set_config('tcr.owner_subject','owner'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('tcr.member_subject','member'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('tcr.owner',atum.matrix_resolve_principal(current_setting('tcr.issuer'),current_setting('tcr.owner_subject'))->>'principal',true);
select set_config('tcr.member',atum.matrix_resolve_principal(current_setting('tcr.issuer'),current_setting('tcr.member_subject'))->>'principal',true);
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('tcr.owner'),
  current_setting('tcr.issuer'),current_setting('tcr.owner_subject'),'@owner:team-channel-room.invalid'),
  'owner has one verified Matrix identity');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('tcr.member'),
  current_setting('tcr.issuer'),current_setting('tcr.member_subject'),'@member:team-channel-room.invalid'),
  'member has one verified Matrix identity');
select set_config('tcr.company',(atum.company_workspace_command(current_setting('tcr.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Channel room TAP'))#>>'{company,id}'),true);
select set_config('tcr.channel',(atum.company_channel_command(current_setting('tcr.owner')::uuid,'create',
  current_setting('tcr.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'displayName','General 团队'))
  #>>'{channel,id}'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tcr.owner'),'invite',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('tcr.member'),'role','member')::text), 'owner invites the second human');
select set_config('tcr.invitation',atum.company_workspace_command(current_setting('tcr.member')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tcr.member'),'accept',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('tcr.invitation'))::text), 'second human joins the company');
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('tcr.member'),
  current_setting('tcr.company'),current_setting('tcr.channel'),jsonb_build_object('requestId',gen_random_uuid(),
  'operation','join','expectedChannelGeneration',(select generation from atum_private.company_channels
    where id=current_setting('tcr.channel')::uuid))::text),
  'the member explicitly joins the non-default public channel under C2');

select set_config('tcr.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('tcr.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('tcr.controller')::uuid,repeat('c',64));
select throws_ok(format('select atum.company_channel_manager_assign(%L,%L,%L,%L,%L)',
  current_setting('tcr.controller'),repeat('c',64),current_setting('tcr.issuer'),'TEAMROOMCOLLISION',
  '@owner:team-channel-room.invalid'),'P0001','matrix_denied',
  'singleton manager assignment cannot claim an existing human Matrix identity');
select set_config('tcr.assignment',atum.company_channel_manager_assign(current_setting('tcr.controller')::uuid,
  repeat('c',64),current_setting('tcr.issuer'),'TEAMROOMMANAGER','@manager:team-channel-room.invalid')::text,true);
select is(current_setting('tcr.assignment')::jsonb->>'schemaVersion','1','singleton assignment is versioned');
select is(current_setting('tcr.assignment')::jsonb->>'assignmentEpoch','1','first singleton assignment starts epoch one');
select set_config('tcr.executor',current_setting('tcr.assignment')::jsonb->>'executorId',true);
select set_config('tcr.manager_principal',current_setting('tcr.assignment')::jsonb->>'managerPrincipal',true);
select set_config('tcr.binding',atum.company_channel_manager_assignment(current_setting('tcr.controller')::uuid,repeat('c',64))::text,true);
select ok((current_setting('tcr.binding')::jsonb->'manager') ?& array['executorId','managerPrincipal','managerUserId',
  'deviceId','assignmentEpoch','storeGeneration','custodyGeneration','sessionState','trustState','role','capabilityProfile'],
  'assignment projects the exact fenced manager identity and custody state');
select is(current_setting('tcr.binding')::jsonb#>>'{manager,role}','shared_sdk_channel_room_manager',
  'assignment exposes the room-only manager role');
select is(current_setting('tcr.binding')::jsonb#>>'{manager,capabilityProfile}','team_space_channel_rooms_only',
  'assignment exposes no generic agent capability');
select matches(current_setting('tcr.binding')::jsonb#>>'{manager,deviceId}','^[A-Z0-9_-]{1,128}$',
  'assigned manager device ids satisfy the closed controller contract');
select throws_ok(format('select atum.company_channel_manager_assign(%L,%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.issuer'),'OTHERROOMMANAGER','@other:team-channel-room.invalid'),
  'PT409','matrix_request_conflict','a second singleton identity cannot replace the assignment');
select throws_ok(format('select atum.company_channel_manager_assignment(%L,%L)',current_setting('tcr.controller'),repeat('d',64)),
  'P0001','matrix_denied','assignment requires the current controller digest');

select set_config('tcr.holder',gen_random_uuid()::text,true);
select set_config('tcr.lease',atum.company_channel_manager_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.executor')::uuid,jsonb_build_object('operation','lease-acquire','holderId',
  current_setting('tcr.holder')::uuid,'assignmentEpoch',1))::text,true);
select is(current_setting('tcr.lease')::jsonb->>'held','true','one manager process obtains the lease');
select set_config('tcr.lease_token',current_setting('tcr.lease')::jsonb->>'leaseToken',true);
select is((atum.company_channel_manager_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.executor')::uuid,jsonb_build_object('operation','lease-acquire','holderId',gen_random_uuid(),
  'assignmentEpoch',1))->>'held'),'false','a competing process cannot share a live lease');
select throws_ok(format('select atum.company_channel_manager_controller(%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.executor'),jsonb_build_object('operation','custody-get','holderId',
  current_setting('tcr.holder')::uuid,'leaseToken',repeat('x',64),'assignmentEpoch',1,'storeGeneration',1)::text),
  'P0001','matrix_denied','a fabricated lease token cannot read custody');

select set_config('tcr.session_begin',atum.company_channel_manager_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.executor')::uuid,jsonb_build_object('operation','session-begin','action','create','holderId',
  current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'),'assignmentEpoch',1,
  'storeGeneration',1))::text,true);
select is(current_setting('tcr.session_begin')::jsonb->>'providerAllowed','true',
  'exactly one external session create is authorized');
select set_config('tcr.session_operation',current_setting('tcr.session_begin')::jsonb->>'sessionOperationId',true);
select set_config('tcr.session_expires',(clock_timestamp()+interval '30 minutes')::text,true);
select lives_ok(format('select atum.company_channel_manager_controller(%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.executor'),jsonb_build_object('operation','session-commit','operationId',
  current_setting('tcr.session_operation'),'sessionId','TEAMROOMSESSION1','expiresAt',
  current_setting('tcr.session_expires'),'holderId',current_setting('tcr.holder')::uuid,
  'leaseToken',current_setting('tcr.lease_token'),'assignmentEpoch',1,'storeGeneration',1)::text),
  'known provider session is committed under the exact operation and lease');
select throws_ok(format('select atum.company_channel_manager_controller(%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.executor'),jsonb_build_object('operation','session-abandon','operationId',
  current_setting('tcr.session_operation'),'sessionId','TEAMROOMSESSION1','expiresAt',
  (current_setting('tcr.session_expires')::timestamptz+interval '1 second')::text)::text),
  'P0001','matrix_denied','a changed post-commit compensation replay cannot revoke the active manager session');
select is((atum.company_channel_manager_assignment(current_setting('tcr.controller')::uuid,repeat('c',64))
  #>>'{manager,sessionState}'),'active','changed compensation replay leaves the committed session active');
select set_config('tcr.custody',atum.company_channel_manager_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.executor')::uuid,jsonb_build_object('operation','custody-put','holderId',
  current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'),'assignmentEpoch',1,
  'storeGeneration',1,'expectedGeneration',0,'sealed',repeat('A',64)))::text,true);
select is(current_setting('tcr.custody')::jsonb->>'generation','1','sealed custody is published once');
select is(current_setting('tcr.custody')::jsonb->>'sealed',repeat('A',64),'custody returns only the sealed envelope');
select is((atum.company_channel_manager_assignment(current_setting('tcr.controller')::uuid,repeat('c',64))
  #>>'{manager,trustState}'),'active','live session plus custody activates manager trust');
select throws_ok(format('select atum.company_channel_manager_controller(%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.executor'),jsonb_build_object('operation','custody-put','holderId',
  current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'),'assignmentEpoch',1,
  'storeGeneration',1,'expectedGeneration',1,'sealed',repeat('B',64))::text),
  'PT409','matrix_request_conflict','published recovery identity cannot be overwritten');

select set_config('tcr.plan',atum.company_channel_room_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.company')::uuid,current_setting('tcr.channel')::uuid,'{"operation":"plan"}')::text,true);
select is(current_setting('tcr.plan')::jsonb->>'displayName','General 团队','room plan preserves the Unicode channel name');
select is(current_setting('tcr.plan')::jsonb->>'roomState','not_provisioned','new logical channel has no fabricated room');
select is(jsonb_array_length(current_setting('tcr.plan')::jsonb->'members'),2,'plan carries both verified active humans');
select is(jsonb_array_length(current_setting('tcr.plan')::jsonb->'exclusions'),0,'plan starts with no banned human');
select set_config('tcr.attempt',current_setting('tcr.plan')::jsonb->>'attemptId',true);
select set_config('tcr.company_generation',current_setting('tcr.plan')::jsonb->>'companyGeneration',true);
select set_config('tcr.channel_generation',current_setting('tcr.plan')::jsonb->>'channelGeneration',true);
select ok(exists(select 1 from jsonb_array_elements(
  atum.company_channel_work(current_setting('tcr.controller')::uuid,repeat('c',64),null,null,null)->'channels') c
  where c#>>'{channelId}'=current_setting('tcr.channel')),
  'new channel is discoverable as manager work');

select set_config('tcr.begin',atum.company_channel_room_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.company')::uuid,current_setting('tcr.channel')::uuid,jsonb_build_object('operation','begin-create',
  'attemptId',current_setting('tcr.attempt'),'authorityGeneration',current_setting('tcr.company_generation')::bigint,
  'channelGeneration',current_setting('tcr.channel_generation')::bigint,'managerAssignmentEpoch',1,
  'holderId',current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token')))::text,true);
select is(current_setting('tcr.begin')::jsonb->>'createAllowed','true','first immutable create attempt may cross Matrix');
select is((atum.company_channel_room_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.company')::uuid,current_setting('tcr.channel')::uuid,jsonb_build_object('operation','begin-create',
  'attemptId',current_setting('tcr.attempt'),'authorityGeneration',current_setting('tcr.company_generation')::bigint,
  'channelGeneration',current_setting('tcr.channel_generation')::bigint,'managerAssignmentEpoch',1,
  'holderId',current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token')))->>'createAllowed'),
  'false','lost create reply never authorizes a second create');
select is((atum.company_channel_room_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.company')::uuid,current_setting('tcr.channel')::uuid,'{"operation":"plan"}')->>'createState'),
  'unknown','lost create remains an explicit recover state');

select set_config('tcr.room','!general:team-channel-room.invalid',true);
select lives_ok(format('select atum.company_channel_room_controller(%L,%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.company'),current_setting('tcr.channel'),jsonb_build_object('operation','bind',
  'attemptId',current_setting('tcr.attempt'),'authorityGeneration',current_setting('tcr.company_generation')::bigint,
  'channelGeneration',current_setting('tcr.channel_generation')::bigint,'managerAssignmentEpoch',1,
  'holderId',current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'),
  'roomId',current_setting('tcr.room'),'roomDigest',repeat('a',64))::text),
  'recovered immutable room is bound once');
select throws_ok(format('select atum.company_channel_room_controller(%L,%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.company'),current_setting('tcr.channel'),jsonb_build_object('operation','bind',
  'attemptId',current_setting('tcr.attempt'),'authorityGeneration',current_setting('tcr.company_generation')::bigint,
  'channelGeneration',current_setting('tcr.channel_generation')::bigint,'managerAssignmentEpoch',1,
  'holderId',current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'),
  'roomId','!other:team-channel-room.invalid','roomDigest',repeat('a',64))::text),
  'PT409','matrix_request_conflict','immutable room binding cannot be replaced');

select set_config('tcr.plan',atum.company_channel_room_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.company')::uuid,current_setting('tcr.channel')::uuid,'{"operation":"plan"}')::text,true);
select lives_ok(format('select atum.company_channel_room_controller(%L,%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.company'),current_setting('tcr.channel'),jsonb_build_object('operation','reconciled',
  'attemptId',current_setting('tcr.attempt'),'authorityGeneration',(current_setting('tcr.plan')::jsonb->>'companyGeneration')::bigint,
  'channelGeneration',(current_setting('tcr.plan')::jsonb->>'channelGeneration')::bigint,'managerAssignmentEpoch',1,
  'holderId',current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'),
  'roomId',current_setting('tcr.room'),'memberPrincipals',(select coalesce(jsonb_agg(e->'principal' order by e->>'principal'),'[]')
    from jsonb_array_elements(current_setting('tcr.plan')::jsonb->'members') e),
  'excludedPrincipals','[]'::jsonb,'channelState','provisioning','policyWitness',repeat('b',64))::text),
  'exact roster and room-policy witness make the channel ready');
select is((atum.company_channel_command(current_setting('tcr.member')::uuid,'read',current_setting('tcr.company')::uuid,
  current_setting('tcr.channel')::uuid,'{}')#>>'{room,state}'),'ready','joined human sees the ready room');
select is((atum.company_channel_command(current_setting('tcr.member')::uuid,'read',current_setting('tcr.company')::uuid,
  current_setting('tcr.channel')::uuid,'{}')#>>'{room,roomId}'),current_setting('tcr.room'),
  'room ID appears only after the current witness');
select set_config('tcr.plan_v11',atum.company_channel_room_plan_v11(current_setting('tcr.controller')::uuid,
  repeat('c',64),current_setting('tcr.company')::uuid,current_setting('tcr.channel')::uuid,1)::text,true);
select is(current_setting('tcr.plan_v11')::jsonb->>'schemaVersion','2',
  'the successor room plan is schemaVersion 2');
select is(jsonb_array_length(current_setting('tcr.plan_v11')::jsonb->'desiredRecipients'),2,
  'the successor room plan derives the exact admitted recipients');

-- 0276 A-2/A-1: Matrix may have accepted an invite before the generation recheck
-- prevents its acknowledgement. Absence from reconciled_members is not proof of no access;
-- the ordinary reconciled witness must both ban and complete this removal.
select set_config('tcr.race_subject','race'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('tcr.race_member',atum.matrix_resolve_principal(current_setting('tcr.issuer'),
  current_setting('tcr.race_subject'))->>'principal',true);
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('tcr.race_member'),
  current_setting('tcr.issuer'),current_setting('tcr.race_subject'),'@race:team-channel-room.invalid'),
  'race member has one verified Matrix identity');
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tcr.owner'),'invite',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('tcr.race_member'),'role','member')::text),
  'race member is invited after the last acknowledged roster');
select set_config('tcr.race_invitation',(select invitation::text from atum_private.company_memberships
  where company=current_setting('tcr.company')::uuid and member=current_setting('tcr.race_member')::uuid),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tcr.race_member'),'accept',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('tcr.race_invitation'))::text),
  'race member becomes active before any room acknowledgement');
select ok(not (select current_setting('tcr.race_member')::uuid=any(reconciled_members)
  from atum_private.company_channel_rooms where company=current_setting('tcr.company')::uuid
    and channel=current_setting('tcr.channel')::uuid),
  'race fixture is absent from the last acknowledged room roster');
select set_config('tcr.race_ref',(select member_ref from atum_private.company_member_refs
  where company=current_setting('tcr.company')::uuid and member=current_setting('tcr.race_member')::uuid),true);
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('tcr.owner'),'remove-member',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberRef',current_setting('tcr.race_ref'))::text),
  'race member removal enters the shared revocation core');
select is((select state from atum_private.company_memberships where company=current_setting('tcr.company')::uuid
  and member=current_setting('tcr.race_member')::uuid),'revoking',
  'an invited-but-unacknowledged external grant remains revoking before a ban witness');
select set_config('tcr.plan',atum.company_channel_room_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.company')::uuid,current_setting('tcr.channel')::uuid,'{"operation":"plan"}')::text,true);
select lives_ok(format('select atum.company_channel_room_controller(%L,%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.company'),current_setting('tcr.channel'),jsonb_build_object('operation','reconciled',
  'attemptId',current_setting('tcr.attempt'),'authorityGeneration',(current_setting('tcr.plan')::jsonb->>'companyGeneration')::bigint,
  'channelGeneration',(current_setting('tcr.plan')::jsonb->>'channelGeneration')::bigint,'managerAssignmentEpoch',1,
  'holderId',current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'),
  'roomId',current_setting('tcr.room'),'memberPrincipals',(select coalesce(jsonb_agg(e->'principal' order by e->>'principal'),'[]')
    from jsonb_array_elements(current_setting('tcr.plan')::jsonb->'members') e),
  'excludedPrincipals',(select coalesce(jsonb_agg(e->'principal' order by e->>'principal'),'[]')
    from jsonb_array_elements(current_setting('tcr.plan')::jsonb->'exclusions') e),
  'channelState','active','policyWitness',repeat('9',64))::text),
  'the existing controller witness path records the race ban');
select is((select state from atum_private.company_memberships where company=current_setting('tcr.company')::uuid
  and member=current_setting('tcr.race_member')::uuid),'removed',
  'the final witnessed ban atomically completes removal without a second RPC');
select is((select reconciled_authority_generation from atum_private.company_channel_rooms
  where company=current_setting('tcr.company')::uuid and channel=current_setting('tcr.channel')::uuid),
  (select generation from atum_private.company_workspaces where principal=current_setting('tcr.company')::uuid),
  'atomic completion carries the accepted room witness across its completion generation');

-- O4: losing the mapping after this person was acknowledged cannot be interpreted as
-- proof that they never had Matrix access. Work hides the unsafe channel and direct plan
-- remains fail-closed until the exact identity is restored.
delete from atum_private.human_matrix_users where principal=current_setting('tcr.member')::uuid;
select set_config('tcr.member_ref',(select member_ref from atum_private.company_member_refs
  where company=current_setting('tcr.company')::uuid and member=current_setting('tcr.member')::uuid),true);
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('tcr.owner'),'remove-member',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberRef',current_setting('tcr.member_ref'))::text),
  'previously acknowledged now-unmapped member enters fail-closed revocation');
select is((select state from atum_private.company_memberships where company=current_setting('tcr.company')::uuid
  and member=current_setting('tcr.member')::uuid),'revoking',
  'acknowledged now-unmapped member does not complete without a ban');
select ok(not exists(select 1 from jsonb_array_elements(
  atum.company_channel_work(current_setting('tcr.controller')::uuid,repeat('c',64),null,null,null)->'channels') c
  where c#>>'{channelId}'=current_setting('tcr.channel')),
  'global work omits an acknowledged now-unmapped exclusion instead of returning an unsafe plan');
select throws_ok(format('select atum.company_channel_room_controller(%L,%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.company'),current_setting('tcr.channel'),'{"operation":"plan"}'),
  'PT503','matrix_unavailable','direct plan fails closed for an acknowledged now-unmapped exclusion');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('tcr.member'),
  current_setting('tcr.issuer'),current_setting('tcr.member_subject'),'@member:team-channel-room.invalid'),
  'restoring the exact Matrix identity makes the witnessed ban actionable');
select set_config('tcr.plan',atum.company_channel_room_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.company')::uuid,current_setting('tcr.channel')::uuid,'{"operation":"plan"}')::text,true);
select lives_ok(format('select atum.company_channel_room_controller(%L,%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.company'),current_setting('tcr.channel'),jsonb_build_object('operation','reconciled',
  'attemptId',current_setting('tcr.attempt'),'authorityGeneration',(current_setting('tcr.plan')::jsonb->>'companyGeneration')::bigint,
  'channelGeneration',(current_setting('tcr.plan')::jsonb->>'channelGeneration')::bigint,'managerAssignmentEpoch',1,
  'holderId',current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'),
  'roomId',current_setting('tcr.room'),'memberPrincipals',(select coalesce(jsonb_agg(e->'principal' order by e->>'principal'),'[]')
    from jsonb_array_elements(current_setting('tcr.plan')::jsonb->'members') e),
  'excludedPrincipals',(select coalesce(jsonb_agg(e->'principal' order by e->>'principal'),'[]')
    from jsonb_array_elements(current_setting('tcr.plan')::jsonb->'exclusions') e),
  'channelState','active','policyWitness',repeat('8',64))::text),
  'restored identity permits the exact ban witness');
select is((select state from atum_private.company_memberships where company=current_setting('tcr.company')::uuid
  and member=current_setting('tcr.member')::uuid),'removed','O4 removal completes only after the witnessed ban');
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tcr.owner'),'invite',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('tcr.member'),'role','member')::text), 'O4 member receives a fresh invitation');
select set_config('tcr.invitation',atum.company_workspace_command(current_setting('tcr.member')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tcr.member'),'accept',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('tcr.invitation'))::text), 'O4 member rejoins for the two-room witness proof');

-- A second bound room proves one accepted ban cannot complete the membership while
-- another room still awaits its own witness.
select set_config('tcr.channel_two',(atum.company_channel_command(current_setting('tcr.owner')::uuid,'create',
  current_setting('tcr.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Second room'))
  #>>'{channel,id}'),true);
select set_config('tcr.plan_two',atum.company_channel_room_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.company')::uuid,current_setting('tcr.channel_two')::uuid,'{"operation":"plan"}')::text,true);
select set_config('tcr.attempt_two',current_setting('tcr.plan_two')::jsonb->>'attemptId',true);
select lives_ok(format('select atum.company_channel_room_controller(%L,%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.company'),current_setting('tcr.channel_two'),jsonb_build_object('operation','begin-create',
  'attemptId',current_setting('tcr.attempt_two'),'authorityGeneration',(current_setting('tcr.plan_two')::jsonb->>'companyGeneration')::bigint,
  'channelGeneration',(current_setting('tcr.plan_two')::jsonb->>'channelGeneration')::bigint,'managerAssignmentEpoch',1,
  'holderId',current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'))::text),
  'second room create crosses the provider fence once');
select set_config('tcr.room_two','!second:team-channel-room.invalid',true);
select lives_ok(format('select atum.company_channel_room_controller(%L,%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.company'),current_setting('tcr.channel_two'),jsonb_build_object('operation','bind',
  'attemptId',current_setting('tcr.attempt_two'),'authorityGeneration',(current_setting('tcr.plan_two')::jsonb->>'companyGeneration')::bigint,
  'channelGeneration',(current_setting('tcr.plan_two')::jsonb->>'channelGeneration')::bigint,'managerAssignmentEpoch',1,
  'holderId',current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'),
  'roomId',current_setting('tcr.room_two'),'roomDigest',repeat('7',64))::text), 'second room binds immutably');
select set_config('tcr.plan_two',atum.company_channel_room_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.company')::uuid,current_setting('tcr.channel_two')::uuid,'{"operation":"plan"}')::text,true);
select lives_ok(format('select atum.company_channel_room_controller(%L,%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.company'),current_setting('tcr.channel_two'),jsonb_build_object('operation','reconciled',
  'attemptId',current_setting('tcr.attempt_two'),'authorityGeneration',(current_setting('tcr.plan_two')::jsonb->>'companyGeneration')::bigint,
  'channelGeneration',(current_setting('tcr.plan_two')::jsonb->>'channelGeneration')::bigint,'managerAssignmentEpoch',1,
  'holderId',current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'),
  'roomId',current_setting('tcr.room_two'),'memberPrincipals',(select coalesce(jsonb_agg(e->'principal' order by e->>'principal'),'[]')
    from jsonb_array_elements(current_setting('tcr.plan_two')::jsonb->'members') e),
  'excludedPrincipals',(select coalesce(jsonb_agg(e->'principal' order by e->>'principal'),'[]')
    from jsonb_array_elements(current_setting('tcr.plan_two')::jsonb->'exclusions') e),
  'channelState','provisioning','policyWitness',repeat('6',64))::text), 'second room starts from an exact ready roster');

select lives_ok(format('select atum.company_channel_command(%L,%L,%L,%L,%L)',current_setting('tcr.owner'),'archive',
  current_setting('tcr.company'),current_setting('tcr.channel'),jsonb_build_object('requestId',gen_random_uuid())::text),
  'admin archives the logical channel');
select is((atum.company_channel_command(current_setting('tcr.owner')::uuid,'read',current_setting('tcr.company')::uuid,
  current_setting('tcr.channel')::uuid,'{}')#>>'{room,state}'),'reconciling',
  'archive is not ready until Matrix posting policy is witnessed');
select set_config('tcr.plan',atum.company_channel_room_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.company')::uuid,current_setting('tcr.channel')::uuid,'{"operation":"plan"}')::text,true);
select is(current_setting('tcr.plan')::jsonb->>'posting','archived_read_only','archive plan requires read-only posting');
select lives_ok(format('select atum.company_channel_room_controller(%L,%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.company'),current_setting('tcr.channel'),jsonb_build_object('operation','reconciled',
  'attemptId',current_setting('tcr.attempt'),'authorityGeneration',(current_setting('tcr.plan')::jsonb->>'companyGeneration')::bigint,
  'channelGeneration',(current_setting('tcr.plan')::jsonb->>'channelGeneration')::bigint,'managerAssignmentEpoch',1,
  'holderId',current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'),
  'roomId',current_setting('tcr.room'),'memberPrincipals',(select coalesce(jsonb_agg(e->'principal' order by e->>'principal'),'[]')
    from jsonb_array_elements(current_setting('tcr.plan')::jsonb->'members') e),
  'excludedPrincipals',(select coalesce(jsonb_agg(e->'principal' order by e->>'principal'),'[]')
    from jsonb_array_elements(current_setting('tcr.plan')::jsonb->'exclusions') e),
  'channelState','archived','policyWitness',repeat('c',64))::text),
  'archive becomes ready only after the policy witness');
select is((atum.company_channel_command(current_setting('tcr.owner')::uuid,'read',current_setting('tcr.company')::uuid,
  current_setting('tcr.channel')::uuid,'{}')#>>'{room,state}'),'ready','archived channel remains readable when reconciled');

-- A withdrawn pending invitation never had Matrix access. It completes immediately and
-- leaves no exclusion rows even though this company has attempted rooms.
select set_config('tcr.withdrawn_subject','withdrawn'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('tcr.withdrawn_member',atum.matrix_resolve_principal(current_setting('tcr.issuer'),
  current_setting('tcr.withdrawn_subject'))->>'principal',true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tcr.owner'),'invite',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('tcr.withdrawn_member'),'role','member')::text), 'pending invitation is created');
select set_config('tcr.withdrawn_ref',(select member_ref from atum_private.company_member_refs
  where company=current_setting('tcr.company')::uuid and member=current_setting('tcr.withdrawn_member')::uuid),true);
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('tcr.owner'),'remove-member',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberRef',current_setting('tcr.withdrawn_ref'))::text), 'admin withdraws the pending invitation');
select is((select state from atum_private.company_memberships where company=current_setting('tcr.company')::uuid
  and member=current_setting('tcr.withdrawn_member')::uuid),'removed','withdrawn invitation never re-enters revoking');
select is((select count(*)::text from atum_private.company_member_removal_channels
  where company=current_setting('tcr.company')::uuid and member=current_setting('tcr.withdrawn_member')::uuid),'0',
  'withdrawn invitation retains no impossible Matrix ban work');

-- An accepted but never-mapped person was never admitted to Matrix. Removal therefore
-- completes and both context/work omit its impossible exclusion instead of 503/hot-loop.
select set_config('tcr.no_identity_subject','noidentity'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('tcr.no_identity_member',atum.matrix_resolve_principal(current_setting('tcr.issuer'),
  current_setting('tcr.no_identity_subject'))->>'principal',true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tcr.owner'),'invite',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('tcr.no_identity_member'),'role','member')::text), 'never-mapped person is invited');
select set_config('tcr.no_identity_invitation',(select invitation::text from atum_private.company_memberships
  where company=current_setting('tcr.company')::uuid and member=current_setting('tcr.no_identity_member')::uuid),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tcr.no_identity_member'),'accept',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('tcr.no_identity_invitation'))::text), 'never-mapped person accepts on the platform');
select set_config('tcr.no_identity_ref',(select member_ref from atum_private.company_member_refs
  where company=current_setting('tcr.company')::uuid and member=current_setting('tcr.no_identity_member')::uuid),true);
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('tcr.owner'),'remove-member',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberRef',current_setting('tcr.no_identity_ref'))::text), 'never-mapped active person is removed');
select is((select state from atum_private.company_memberships where company=current_setting('tcr.company')::uuid
  and member=current_setting('tcr.no_identity_member')::uuid),'removed','zero-identity person cannot stay revoking forever');
select is((select count(*)::text from atum_private.company_member_removal_channels
  where company=current_setting('tcr.company')::uuid and member=current_setting('tcr.no_identity_member')::uuid),'0',
  'zero-identity removal retains no phantom exclusion');
select lives_ok(format('select atum.company_channel_room_controller(%L,%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.company'),current_setting('tcr.channel'),'{"operation":"plan"}'),
  'room context remains available after a zero-identity exclusion is skipped');

-- 0276 A-3: a new active person with no Matrix mapping is pending admission. Their
-- admission cannot hold an unrelated, mapped revocation hostage.
select set_config('tcr.unmapped_subject','unmapped'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('tcr.unmapped_member',atum.matrix_resolve_principal(current_setting('tcr.issuer'),
  current_setting('tcr.unmapped_subject'))->>'principal',true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tcr.owner'),'invite',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('tcr.unmapped_member'),'role','member')::text),
  'unmapped person receives a platform invitation');
select set_config('tcr.unmapped_invitation',(select invitation::text from atum_private.company_memberships
  where company=current_setting('tcr.company')::uuid and member=current_setting('tcr.unmapped_member')::uuid),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tcr.unmapped_member'),'accept',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('tcr.unmapped_invitation'))::text),
  'unmapped person becomes a pending channel admission');

select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('tcr.owner'),'remove-member',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberRef',current_setting('tcr.member_ref'))::text), 'removal immediately starts fail-closed reconciliation');
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,%L,%L)',current_setting('tcr.member'),'read',
  current_setting('tcr.company'),current_setting('tcr.channel'),'{}'),
  'P0001','matrix_denied','revoking human immediately loses platform channel access');
select set_config('tcr.plan',atum.company_channel_room_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.company')::uuid,current_setting('tcr.channel')::uuid,'{"operation":"plan"}')::text,true);
select is(jsonb_array_length(current_setting('tcr.plan')::jsonb->'members'),1,'revoking human leaves the active roster');
select ok(exists(select 1 from jsonb_array_elements(current_setting('tcr.plan')::jsonb->'exclusions') e
  where e->>'principal'=current_setting('tcr.member')),
  'revoking human is an explicit room-ban target despite the unresolved admission');
select ok(not exists(select 1 from jsonb_array_elements(current_setting('tcr.plan')::jsonb->'members') e
  where e->>'principal'=current_setting('tcr.unmapped_member')),
  'the never-acknowledged unresolved admission is omitted from the ban pass');
select ok(exists(select 1 from jsonb_array_elements(
  atum.company_channel_work(current_setting('tcr.controller')::uuid,repeat('c',64),null,null,null)->'channels') c
  where c#>>'{channelId}'=current_setting('tcr.channel')),
  'an unmapped new admission does not hide mapped revocation work');
select lives_ok(format('select atum.company_channel_room_controller(%L,%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.company'),current_setting('tcr.channel'),jsonb_build_object('operation','reconciled',
  'attemptId',current_setting('tcr.attempt'),'authorityGeneration',(current_setting('tcr.plan')::jsonb->>'companyGeneration')::bigint,
  'channelGeneration',(current_setting('tcr.plan')::jsonb->>'channelGeneration')::bigint,'managerAssignmentEpoch',1,
  'holderId',current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'),
  'roomId',current_setting('tcr.room'),'memberPrincipals',(select coalesce(jsonb_agg(e->'principal' order by e->>'principal'),'[]')
    from jsonb_array_elements(current_setting('tcr.plan')::jsonb->'members') e),
  'excludedPrincipals',(select coalesce(jsonb_agg(e->'principal' order by e->>'principal'),'[]')
    from jsonb_array_elements(current_setting('tcr.plan')::jsonb->'exclusions') e),
  'channelState','archived','policyWitness',repeat('d',64))::text), 'manager records the exact ban witness');
select is((select state from atum_private.company_memberships where company=current_setting('tcr.company')::uuid
  and member=current_setting('tcr.member')::uuid),'revoking',
  'one room witness cannot complete membership while the second room still awaits its ban');
select ok(exists(select 1 from jsonb_array_elements(
  atum.company_channel_work(current_setting('tcr.controller')::uuid,repeat('c',64),null,null,null)->'channels') c
  where c#>>'{channelId}'=current_setting('tcr.channel')),
  'a witnessed channel remains bounded work while another channel holds revocation open');
select ok(exists(select 1 from jsonb_array_elements(
  atum.company_channel_work(current_setting('tcr.controller')::uuid,repeat('c',64),null,null,null)->'channels') c
  where c#>>'{channelId}'=current_setting('tcr.channel_two')),
  'the second channel remains due until its own exact ban witness');
select set_config('tcr.plan_two',atum.company_channel_room_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.company')::uuid,current_setting('tcr.channel_two')::uuid,'{"operation":"plan"}')::text,true);
select ok(exists(select 1 from jsonb_array_elements(current_setting('tcr.plan_two')::jsonb->'exclusions') e
  where e->>'principal'=current_setting('tcr.member')),
  'second channel independently plans the pending member ban');
select lives_ok(format('select atum.company_channel_room_controller(%L,%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.company'),current_setting('tcr.channel_two'),jsonb_build_object('operation','reconciled',
  'attemptId',current_setting('tcr.attempt_two'),'authorityGeneration',(current_setting('tcr.plan_two')::jsonb->>'companyGeneration')::bigint,
  'channelGeneration',(current_setting('tcr.plan_two')::jsonb->>'channelGeneration')::bigint,'managerAssignmentEpoch',1,
  'holderId',current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'),
  'roomId',current_setting('tcr.room_two'),'memberPrincipals',(select coalesce(jsonb_agg(e->'principal' order by e->>'principal'),'[]')
    from jsonb_array_elements(current_setting('tcr.plan_two')::jsonb->'members') e),
  'excludedPrincipals',(select coalesce(jsonb_agg(e->'principal' order by e->>'principal'),'[]')
    from jsonb_array_elements(current_setting('tcr.plan_two')::jsonb->'exclusions') e),
  'channelState','active','policyWitness',repeat('5',64))::text), 'second room records its exact ban witness');
select is((select state from atum_private.company_memberships where company=current_setting('tcr.company')::uuid
  and member=current_setting('tcr.member')::uuid),'removed',
  'the final room witness atomically completes membership');
select ok(not exists(select 1 from jsonb_array_elements(
  atum.company_channel_work(current_setting('tcr.controller')::uuid,repeat('c',64),null,null,null)->'channels') c
  where c#>>'{channelId}' in (current_setting('tcr.channel'),current_setting('tcr.channel_two'))),
  'completed bans do not hot-loop on either room while the omitted admission is still unmapped');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('tcr.unmapped_member'),
  current_setting('tcr.issuer'),current_setting('tcr.unmapped_subject'),'@unmapped:team-channel-room.invalid'),
  'later identity mapping lets an ordinary pass admit the pending person');
select ok(exists(select 1 from jsonb_array_elements(
  atum.company_channel_work(current_setting('tcr.controller')::uuid,repeat('c',64),null,null,null)->'channels') c
  where c#>>'{channelId}'=current_setting('tcr.channel')),
  'identity resolution reschedules the pending admission');

select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tcr.owner'),'invite',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('tcr.member'),'role','member')::text), 'removed human receives a fresh invitation');
select set_config('tcr.invitation',atum.company_workspace_command(current_setting('tcr.member')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tcr.member'),'accept',
  current_setting('tcr.company'),jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('tcr.invitation'))::text), 'freshly invited human rejoins normally');
select is((select count(*)::text from atum_private.company_member_removal_channels
  where company=current_setting('tcr.company')::uuid and member=current_setting('tcr.member')::uuid),'0',
  'fresh invitation clears old ban work without restoring any project grant');

-- Exceed one page without exceeding either company's 100-channel limit. The
-- row-number cursor interleaves companies by per-company rank.
select set_config('tcr.company_two',(atum.company_workspace_command(current_setting('tcr.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Channel room overflow TAP'))#>>'{company,id}'),true);
insert into atum_private.company_channels(company,display_name,created_by)
select current_setting('tcr.company')::uuid,'Overflow A '||n,current_setting('tcr.owner')::uuid
from generate_series(1,50) n;
insert into atum_private.company_channels(company,display_name,created_by)
select current_setting('tcr.company_two')::uuid,'Overflow B '||n,current_setting('tcr.owner')::uuid
from generate_series(1,52) n;
select set_config('tcr.work_one',atum.company_channel_work(current_setting('tcr.controller')::uuid,repeat('c',64),null,null,null)::text,true);
select is(jsonb_array_length(current_setting('tcr.work_one')::jsonb->'channels'),100,
  'work returns a complete bounded page of 100');
select ok(current_setting('tcr.work_one')::jsonb->'nextCursor'<>'null'::jsonb,
  'work above 100 returns an explicit continuation cursor');
select isnt(current_setting('tcr.work_one')::jsonb#>>'{channels,0,companyId}',
  current_setting('tcr.work_one')::jsonb#>>'{channels,1,companyId}',
  'fair ordering gives both companies work before either gets its second item');
-- Rank is computed over every immutable channel row before `due` is filtered.
-- Prove that completing an earlier item between pages cannot renumber and skip
-- the surviving tail.
update atum_private.company_channels set state='active',archived_at=null
where company=(current_setting('tcr.work_one')::jsonb#>>'{channels,0,companyId}')::uuid
  and id=(current_setting('tcr.work_one')::jsonb#>>'{channels,0,channelId}')::uuid;
update atum_private.company_channel_rooms r set
  create_attempted=true,
  room=coalesce(r.room,'!page'||replace(r.channel::text,'-','')||':team-channel-room.invalid'),
  room_digest=coalesce(r.room_digest,repeat('e',64)),policy_witness=repeat('f',64),
  reconciled_authority_generation=w.generation,
  reconciled_channel_generation=c.generation,reconciled_manager_epoch=1,
  reconciled_channel_state=c.state,
  reconciled_members=coalesce((select array_agg(cm.member order by cm.member)
    from atum_private.company_memberships cm join atum.principals h on h.id=cm.member
    where cm.company=r.company and cm.state='active' and h.kind='human' and h.state='active'),'{}'::uuid[]),
  reconciled_exclusions=coalesce((select array_agg(x.member order by x.member)
    from atum_private.company_member_removal_channels x join atum_private.company_memberships cm
      on cm.company=x.company and cm.member=x.member
    where x.company=r.company and x.channel=r.channel and cm.state in ('revoking','removed')),'{}'::uuid[])
from atum_private.company_workspaces w,atum_private.company_channels c
where r.company=(current_setting('tcr.work_one')::jsonb#>>'{channels,0,companyId}')::uuid
  and r.channel=(current_setting('tcr.work_one')::jsonb#>>'{channels,0,channelId}')::uuid
  and w.principal=r.company and c.company=r.company and c.id=r.channel;
select set_config('tcr.work_two',atum.company_channel_work(current_setting('tcr.controller')::uuid,repeat('c',64),
  (current_setting('tcr.work_one')::jsonb#>>'{nextCursor,rank}')::bigint,
  (current_setting('tcr.work_one')::jsonb#>>'{nextCursor,companyId}')::uuid,
  (current_setting('tcr.work_one')::jsonb#>>'{nextCursor,channelId}')::uuid)::text,true);
select is(jsonb_array_length(current_setting('tcr.work_two')::jsonb->'channels'),
  (select count(*)::integer-100 from atum_private.company_channels
    where company in (current_setting('tcr.company')::uuid,current_setting('tcr.company_two')::uuid)),
  'stable fair cursor returns every tail channel after earlier work completes');
select is(current_setting('tcr.work_two')::jsonb->'nextCursor','null'::jsonb,
  'last work page terminates the cursor');

select set_config('tcr.collision_subject','collision'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('tcr.collision',atum.matrix_resolve_principal(current_setting('tcr.issuer'),
  current_setting('tcr.collision_subject'))->>'principal',true);
select throws_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('tcr.collision'),
  current_setting('tcr.issuer'),current_setting('tcr.collision_subject'),'@manager:team-channel-room.invalid'),
  'PT409','matrix_conflict','manager Matrix identity cannot later be claimed by a human');
select throws_ok(format('select atum.matrix_assign_agent(%L,%L,%L,%L)',current_setting('tcr.collision'),
  current_setting('tcr.issuer'),'TEAMROOMCOLLISIONAGENT','@manager:team-channel-room.invalid'),
  'PT409','matrix_conflict','manager Matrix identity cannot later be claimed by an agent');

select set_config('tcr.rotate',atum.company_channel_manager_controller(current_setting('tcr.controller')::uuid,repeat('c',64),
  current_setting('tcr.executor')::uuid,jsonb_build_object('operation','session-begin','action','rotate','holderId',
  current_setting('tcr.holder')::uuid,'leaseToken',current_setting('tcr.lease_token'),'assignmentEpoch',1,
  'storeGeneration',1))::text,true);
select is(current_setting('tcr.rotate')::jsonb#>>'{manager,sessionState}','active',
  'an in-flight rotation retains the known active session projection');
select is(current_setting('tcr.rotate')::jsonb#>>'{manager,trustState}','active',
  'an in-flight rotation preserves trust until its provider outcome is known');
select lives_ok(format('select atum.company_channel_manager_controller(%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.executor'),jsonb_build_object('operation','session-abandon','operationId',
  current_setting('tcr.rotate')::jsonb->>'sessionOperationId','sessionId','TEAMROOMSESSION1',
  'expiresAt',(clock_timestamp()+interval '30 minutes')::text)::text),
  'known failed provider effect is retained in revoking state after lease withdrawal');
select lives_ok(format('select atum.company_channel_manager_controller(%L,%L,%L,%L)',current_setting('tcr.controller'),
  repeat('c',64),current_setting('tcr.executor'),jsonb_build_object('operation','session-revoked',
  'sessionId','TEAMROOMSESSION1')::text), 'exact provider revocation completes without a lease');
select is((atum.company_channel_manager_assignment(current_setting('tcr.controller')::uuid,repeat('c',64))
  #>>'{manager,sessionState}'),'recovery_needed','revoked manager session is visibly unavailable for recovery');

select * from finish();
rollback;
