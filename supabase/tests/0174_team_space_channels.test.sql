begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok(to_regclass('atum_private.company_channels') is not null,'logical channel authority exists');
select ok(to_regclass('atum_private.company_channel_requests') is not null,'channel mutations have durable idempotency');
select has_function('atum','company_channel_command',array['uuid','text','uuid','uuid','jsonb'],'channel service API exists');
select ok(has_function_privilege('service_role','atum.company_channel_command(uuid,text,uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.company_channel_command(uuid,text,uuid,uuid,jsonb)','EXECUTE'),
  'channel API is service-only');
select ok(not has_table_privilege('service_role','atum_private.company_channels','SELECT,INSERT,UPDATE,DELETE'),
  'service role has no direct channel-table access');

select set_config('tc.issuer','https://channels.invalid/'||gen_random_uuid(),true);
select set_config('tc.owner_subject',md5(gen_random_uuid()::text),true);
select set_config('tc.member_subject',md5(gen_random_uuid()::text),true);
select set_config('tc.owner',atum.matrix_resolve_principal(current_setting('tc.issuer'),current_setting('tc.owner_subject'))->>'principal',true);
select set_config('tc.member',atum.matrix_resolve_principal(current_setting('tc.issuer'),current_setting('tc.member_subject'))->>'principal',true);
select set_config('tc.company',(atum.company_workspace_command(current_setting('tc.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Atum Channels'))#>>'{company,id}'),true);
select set_config('tc.channel_request',gen_random_uuid()::text,true);
select set_config('tc.channel',(atum.company_channel_command(current_setting('tc.owner')::uuid,'create',
  current_setting('tc.company')::uuid,null,jsonb_build_object('requestId',current_setting('tc.channel_request')::uuid,
  'displayName','Ra mắt Việt Nam'))#>>'{channel,id}'),true);

select is(atum.company_channel_command(current_setting('tc.owner')::uuid,'read',current_setting('tc.company')::uuid,
  current_setting('tc.channel')::uuid,'{}')->>'schemaVersion','1','owner reads the new channel');
select is(atum.company_channel_command(current_setting('tc.owner')::uuid,'read',current_setting('tc.company')::uuid,
  current_setting('tc.channel')::uuid,'{}')#>>'{channel,projectId}',null,'channel is independent of projects');
select is(atum.company_channel_command(current_setting('tc.owner')::uuid,'read',current_setting('tc.company')::uuid,
  current_setting('tc.channel')::uuid,'{}')#>>'{room,state}','not_provisioned','logical creation does not fabricate a room');
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,%L,%L)',current_setting('tc.owner'),'read',
  current_setting('tc.company'),gen_random_uuid(),'{}'),'P0001','matrix_not_found','missing channel is not fabricated');
select is((select c#>>'{channel,displayName}' from jsonb_array_elements(
  atum.company_channel_command(current_setting('tc.owner')::uuid,'list',current_setting('tc.company')::uuid,
  null,'{}')->'channels') c where c#>>'{channel,id}'=current_setting('tc.channel')),
  'Ra mắt Việt Nam','directory preserves Unicode channel names');
select is(atum.company_channel_command(current_setting('tc.owner')::uuid,'create',current_setting('tc.company')::uuid,
  null,jsonb_build_object('requestId',current_setting('tc.channel_request')::uuid,'displayName','Ra mắt Việt Nam'))#>>'{channel,id}',
  current_setting('tc.channel'),'exact create replay returns the same channel');
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,null,%L)',current_setting('tc.owner'),'create',
  current_setting('tc.company'),jsonb_build_object('requestId',current_setting('tc.channel_request')::uuid,'displayName','Changed')::text),
  'PT409','matrix_request_conflict','changed replay is refused');
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,null,%L)',current_setting('tc.owner'),'create',
  current_setting('tc.company'),jsonb_build_object('requestId',gen_random_uuid(),'displayName','Ra mắt Việt Nam')::text),
  'PT409','matrix_request_conflict','duplicate channel name with a fresh request is refused');
select lives_ok(format('select atum.company_channel_command(%L,%L,%L,null,%L)',current_setting('tc.owner'),'create',
  current_setting('tc.company'),jsonb_build_object('requestId',gen_random_uuid(),'displayName',repeat('🌙',80))::text),
  'eighty Unicode code points are accepted');
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,null,%L)',current_setting('tc.owner'),'create',
  current_setting('tc.company'),jsonb_build_object('requestId',gen_random_uuid(),'displayName',repeat('🌙',81))::text),
  'P0001','matrix_invalid','eighty-one Unicode code points are refused');

select set_config('tc.project_view',atum.company_workspace_command(current_setting('tc.owner')::uuid,'create-project',
  current_setting('tc.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Launch'))::text,true);
select set_config('tc.project',current_setting('tc.project_view')::jsonb#>>'{projects,0,id}',true);
select is(atum.company_channel_command(current_setting('tc.owner')::uuid,'create',current_setting('tc.company')::uuid,null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Launch room','projectId',current_setting('tc.project')::uuid))
  #>>'{channel,projectId}',current_setting('tc.project'),'a project member may add a navigation-only channel link');
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,null,%L)',current_setting('tc.owner'),'create',
  current_setting('tc.company'),jsonb_build_object('requestId',gen_random_uuid(),'displayName','Hidden project',
    'projectId',gen_random_uuid())::text),'P0001','matrix_denied',
  'an unknown or inaccessible project remains non-enumerable');

select throws_ok(format('select atum.company_channel_command(%L,%L,%L,null,%L)',current_setting('tc.member'),'list',
  current_setting('tc.company'),'{}'),'P0001','matrix_denied','outsider cannot enumerate channels');
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,%L,%L)',current_setting('tc.member'),'read',
  current_setting('tc.company'),current_setting('tc.channel'),'{}'),'P0001','matrix_denied','outsider cannot read a channel');

select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tc.owner'),'invite',
  current_setting('tc.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberPrincipal',current_setting('tc.member'),'role','member')::text),
  'admin invites a second human');
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,%L,%L)',current_setting('tc.member'),'read',
  current_setting('tc.company'),current_setting('tc.channel'),'{}'),'P0001','matrix_denied','invitation alone grants no channel read');
select set_config('tc.invitation',atum.company_workspace_command(current_setting('tc.member')::uuid,'list',null,'{}')#>>'{invitations,0,id}',true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tc.member'),'accept',
  current_setting('tc.company'),jsonb_build_object('requestId',gen_random_uuid(),'invitationId',current_setting('tc.invitation'))::text),
  'invited human accepts');
-- 1.4: company membership no longer admits to every channel. The accepted member is auto-admitted
-- to #general only, so a channel created before they arrived needs their own explicit join.
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,%L,%L)',current_setting('tc.member'),'read',
  current_setting('tc.company'),current_setting('tc.channel'),'{}'),'P0001','matrix_not_found',
  'an accepted member is not admitted to a public channel they have not joined');
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('tc.member'),
  current_setting('tc.company'),current_setting('tc.channel'),jsonb_build_object('requestId',gen_random_uuid(),
  'operation','join','expectedChannelGeneration',(select generation from atum_private.company_channels
    where id=current_setting('tc.channel')::uuid))::text),'the member explicitly joins the public channel');
select is((select count(*)::text from jsonb_array_elements_text(atum.company_channel_command(current_setting('tc.member')::uuid,
  'read',current_setting('tc.company')::uuid,current_setting('tc.channel')::uuid,'{}')->'memberPrincipals')),'2',
  'the roster contains the creator and the member who joined');
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,null,%L)',current_setting('tc.member'),'create',
  current_setting('tc.company'),jsonb_build_object('requestId',gen_random_uuid(),'displayName','Denied')::text),
  'P0001','matrix_denied','ordinary member cannot create a channel');
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tc.owner'),'remove-member',
  current_setting('tc.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberPrincipal',current_setting('tc.member'))::text),
  'member removal enters revocation');
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,null,%L)',current_setting('tc.member'),'list',
  current_setting('tc.company'),'{}'),'P0001','matrix_denied','revoking member cannot enumerate channels');
update atum_private.company_memberships set state='removed'
  where company=current_setting('tc.company')::uuid and member=current_setting('tc.member')::uuid;
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,%L,%L)',current_setting('tc.member'),'read',
  current_setting('tc.company'),current_setting('tc.channel'),'{}'),'P0001','matrix_denied','removed member cannot read a channel');

update atum_private.company_channels set state='active'
  where company=current_setting('tc.company')::uuid and id=current_setting('tc.channel')::uuid;
select set_config('tc.archive_request',gen_random_uuid()::text,true);
select is(atum.company_channel_command(current_setting('tc.owner')::uuid,'archive',current_setting('tc.company')::uuid,
  current_setting('tc.channel')::uuid,jsonb_build_object('requestId',current_setting('tc.archive_request')::uuid))#>>'{channel,state}','archived',
  'admin archives the channel');
select is(atum.company_channel_command(current_setting('tc.owner')::uuid,'archive',current_setting('tc.company')::uuid,
  current_setting('tc.channel')::uuid,jsonb_build_object('requestId',current_setting('tc.archive_request')::uuid))#>>'{channel,state}','archived',
  'exact archive replay is idempotent');
select set_config('tc.restore_request',gen_random_uuid()::text,true);
select is(atum.company_channel_command(current_setting('tc.owner')::uuid,'restore',current_setting('tc.company')::uuid,
  current_setting('tc.channel')::uuid,jsonb_build_object('requestId',current_setting('tc.restore_request')::uuid))#>>'{channel,state}','active',
  'restore returns a previously bound channel to active');
select is(atum.company_channel_command(current_setting('tc.owner')::uuid,'restore',current_setting('tc.company')::uuid,
  current_setting('tc.channel')::uuid,jsonb_build_object('requestId',current_setting('tc.restore_request')::uuid))#>>'{channel,state}','active',
  'exact restore replay is idempotent');
update atum_private.company_channels set state='provisioning'
  where company=current_setting('tc.company')::uuid and id=current_setting('tc.channel')::uuid;
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,%L,%L)',current_setting('tc.owner'),'archive',
  current_setting('tc.company'),current_setting('tc.channel'),jsonb_build_object('requestId',gen_random_uuid())::text),
  'PT409','matrix_request_conflict','provisioning channel cannot skip the frozen lifecycle');

select is((select count(*)::text from atum_private.company_channels c
  where company=current_setting('tc.company')::uuid
    and (system_key is not null or to_jsonb(c)->>'onboarding_role' is not null)),
  case when exists(select 1 from information_schema.columns where table_schema='atum_private'
    and table_name='company_channels' and column_name='onboarding_role') then '2' else '1' end,
  'the two server-created defaults do not consume user channel capacity');
insert into atum_private.company_channels(company,display_name,created_by)
  select current_setting('tc.company')::uuid,'Capacity '||n,current_setting('tc.owner')::uuid
  from generate_series(1,97) n;
select is((select count(*)::text from atum_private.company_channels c
  where company=current_setting('tc.company')::uuid and system_key is null
    and to_jsonb(c)->>'onboarding_role' is null),'100',
  'one hundred user-created channels fit alongside both defaults');
select is((select count(*)::text from atum_private.company_channels
  where company=current_setting('tc.company')::uuid),case when exists(select 1 from information_schema.columns
    where table_schema='atum_private' and table_name='company_channels' and column_name='onboarding_role')
    then '102' else '101' end,
  'the physical collection accounts for the two server-created defaults');
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,null,%L)',current_setting('tc.owner'),'create',
  current_setting('tc.company'),jsonb_build_object('requestId',gen_random_uuid(),'displayName','Over capacity')::text),
  'PT429','matrix_company_limit','channel capacity is enforced');
select * from finish();
rollback;
