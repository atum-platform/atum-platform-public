begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create role company_avatar_0317_probe nologin;
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error'; exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;
create function pg_temp.reconcile_avatar(p_revision bigint) returns jsonb language plpgsql as $$
declare v_plan jsonb; v_invited jsonb; v_banned jsonb; v_possible jsonb;
begin
  v_plan:=atum.company_room_target_plan_v13(current_setting('a.controller')::uuid,repeat('c',64),
    current_setting('a.company')::uuid,jsonb_build_object('kind','channel','channelId',current_setting('a.channel')::uuid),1);
  select coalesce(jsonb_agg(to_jsonb(e->>'memberRef') order by e->>'memberRef'),'[]'::jsonb)
    into v_invited from jsonb_array_elements(v_plan->'desiredRecipients') e;
  select coalesce(jsonb_agg(to_jsonb(e->>'memberRef') order by e->>'memberRef'),'[]'::jsonb)
    into v_banned from jsonb_array_elements(v_plan->'exclusions') e where e ? 'userId';
  select coalesce(jsonb_agg(to_jsonb(e->>'userId') order by e->>'userId'),'[]'::jsonb)
    into v_possible from jsonb_array_elements(v_plan->'possibleGrants') e;
  return atum.company_room_target_reconciled_v13(current_setting('a.controller')::uuid,repeat('c',64),
    current_setting('a.company')::uuid,jsonb_build_object('kind','channel','channelId',current_setting('a.channel')::uuid),
    jsonb_build_object('schemaVersion',4,'companyId',current_setting('a.company')::uuid,
      'target',jsonb_build_object('kind','channel','channelId',current_setting('a.channel')::uuid),
      'planGeneration',(v_plan->>'planGeneration')::bigint,'invitedMemberRefs',v_invited,
      'bannedMemberRefs',v_banned,'witnessedPossibleGrantUserIds',v_possible,
      'metadataRevision',(v_plan#>>'{metadata,metadataRevision}')::bigint,'avatarRevision',p_revision,
      'policyWitness',repeat('a',64),'fence',jsonb_build_object('assignmentEpoch',1,
        'holderId',current_setting('a.holder')::uuid,'leaseToken',current_setting('a.lease'))));
end $$;

select set_config('a.issuer','https://company-avatar.test/'||gen_random_uuid(),true);
select set_config('a.owner',atum.matrix_resolve_principal(current_setting('a.issuer'),'owner')->>'principal',true);
select set_config('a.admin',atum.matrix_resolve_principal(current_setting('a.issuer'),'admin')->>'principal',true);
select set_config('a.member',atum.matrix_resolve_principal(current_setting('a.issuer'),'member')->>'principal',true);
select set_config('a.outsider',atum.matrix_resolve_principal(current_setting('a.issuer'),'outsider')->>'principal',true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('avatar_admin','assigned',current_setting('a.admin')::uuid,1,1),
  ('avatar_member','assigned',current_setting('a.member')::uuid,1,1);
select set_config('a.company',(atum.company_workspace_command_v11(current_setting('a.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Avatar Company'))#>>'{company,id}'),true);
select set_config('a.channel',(select id::text from atum_private.company_channels
  where company=current_setting('a.company')::uuid and system_key='default'),true);

select set_config('a.admin_inv',(atum.company_admin_command(current_setting('a.owner')::uuid,'invitation-create',
  current_setting('a.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','avatar_admin','role','admin'))#>>'{invitation,id}'),true);
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting('a.admin'),
  'invitation-accept',current_setting('a.company'),current_setting('a.admin_inv'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept')),'admin accepts the company invitation');
select set_config('a.member_inv',(atum.company_admin_command(current_setting('a.owner')::uuid,'invitation-create',
  current_setting('a.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','avatar_member','role','member'))#>>'{invitation,id}'),true);
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting('a.member'),
  'invitation-accept',current_setting('a.company'),current_setting('a.member_inv'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept')),'member accepts the company invitation');

select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('a.owner'),
  current_setting('a.issuer'),'owner','@owner:company-avatar.test'),'owner receives one Matrix identity');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('a.admin'),
  current_setting('a.issuer'),'admin','@admin:company-avatar.test'),'admin receives one Matrix identity');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('a.member'),
  current_setting('a.issuer'),'member','@member:company-avatar.test'),'member receives one Matrix identity');

select set_config('a.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('a.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('a.controller')::uuid,repeat('c',64));
select lives_ok(format('select atum.company_channel_manager_assign(%L,%L,%L,%L,%L)',
  current_setting('a.controller'),repeat('c',64),current_setting('a.issuer'),'AVATARMANAGER',
  '@manager:company-avatar.test'),'room manager is assigned');
select set_config('a.executor',(select executor::text from atum_private.company_channel_manager where singleton),true);
select set_config('a.holder',gen_random_uuid()::text,true);
select set_config('a.lease',atum.company_channel_manager_controller(current_setting('a.controller')::uuid,repeat('c',64),
  current_setting('a.executor')::uuid,jsonb_build_object('operation','lease-acquire','holderId',
    current_setting('a.holder')::uuid,'assignmentEpoch',1))#>>'{leaseToken}',true);
update atum_private.company_channels set state='active' where id=current_setting('a.channel')::uuid;
update atum_private.company_channel_rooms set create_attempted=true,room='!chung:company-avatar.test',
  room_digest=repeat('1',64) where company=current_setting('a.company')::uuid
    and channel=current_setting('a.channel')::uuid;

select has_function('atum','company_set_avatar',array['uuid','uuid','jsonb'],
  'the company-workspace/1.7 mutation RPC exists');
select has_function('atum','company_room_target_plan_v13',array['uuid','text','uuid','jsonb','bigint'],
  'the manager can read avatar desired state on plan 1.3');
select has_function('atum','company_room_target_reconciled_v13',array['uuid','text','uuid','jsonb','jsonb'],
  'the manager can acknowledge the exact avatar revision');
with signatures(signature,service_execute) as (values
  ('atum.company_set_avatar(uuid,uuid,jsonb)',true),
  ('atum.company_room_target_plan_v13(uuid,text,uuid,jsonb,bigint)',true),
  ('atum.company_room_target_reconciled_v13(uuid,text,uuid,jsonb,jsonb)',true),
  ('atum.company_channel_work_v11(uuid,text,bigint,uuid,uuid)',true),
  ('atum.company_channel_work_v11_pre_0317(uuid,text,bigint,uuid,uuid)',false),
  ('atum_private.company_channel_room_projection(uuid,uuid)',false),
  ('atum_private.company_channel_room_projection_pre_0317(uuid,uuid)',false)
), roles(role_name,role_label) as (values
  ('anon','anon'),('authenticated','authenticated'),('company_avatar_0317_probe','PUBLIC'),('service_role','service_role'))
select is(has_function_privilege(role_name,signature,'EXECUTE'),
  case when role_name='service_role' then service_execute else false end,
  signature||' EXECUTE for '||role_label) from signatures cross join roles;

select set_config('a.generation',(select generation::text from atum_private.company_workspaces
  where principal=current_setting('a.company')::uuid),true);
select set_config('a.request','31700000-0000-4000-8000-000000000001',true);
select set_config('a.avatar','mxc://matrix.atum.app/company-logo-one',true);
select is(atum.company_set_avatar(current_setting('a.owner')::uuid,current_setting('a.company')::uuid,
  jsonb_build_object('requestId',current_setting('a.request')::uuid,'operation','set_avatar',
    'avatarUri',current_setting('a.avatar'))),jsonb_build_object('schemaVersion',8,'operation','set_avatar',
    'companyId',current_setting('a.company')::uuid,'avatarUri',current_setting('a.avatar'),
    'avatarRevision',1,'replayed',false),'owner sets the uploaded MXC URI');
select is((select avatar_uri from atum_private.company_workspaces where principal=current_setting('a.company')::uuid),
  current_setting('a.avatar'),'the company record durably stores the MXC URI');
select is((select avatar_revision from atum_private.company_workspaces where principal=current_setting('a.company')::uuid),
  1::bigint,'the first avatar advances its own revision');
select is((select generation::text from atum_private.company_workspaces where principal=current_setting('a.company')::uuid),
  current_setting('a.generation'),'visual identity does not falsify the authority generation');
select is((select count(*) from atum_private.company_admin_requests where actor=current_setting('a.owner')::uuid
  and request=current_setting('a.request')::uuid),1::bigint,'the mutation has one idempotency receipt');
select is((select count(*) from atum_private.company_admin_audit where company=current_setting('a.company')::uuid
  and event='avatar' and request=current_setting('a.request')::uuid),1::bigint,'the mutation has one admin audit row');

select is(atum.company_set_avatar(current_setting('a.owner')::uuid,current_setting('a.company')::uuid,
  jsonb_build_object('requestId',current_setting('a.request')::uuid,'operation','set_avatar',
    'avatarUri',current_setting('a.avatar')))->>'replayed','true','exact retry returns the stored receipt');
select is((select avatar_revision from atum_private.company_workspaces where principal=current_setting('a.company')::uuid),
  1::bigint,'exact replay does not advance the revision');
select is((select count(*) from atum_private.company_admin_audit where company=current_setting('a.company')::uuid
  and event='avatar'),1::bigint,'exact replay does not duplicate the audit');

select is((atum.company_set_avatar(current_setting('a.owner')::uuid,current_setting('a.company')::uuid,
  jsonb_build_object('requestId','31700000-0000-4000-8000-000000000002'::uuid,'operation','set_avatar',
    'avatarUri',current_setting('a.avatar')))->>'avatarRevision'),'1',
  'a new request for the current URI is a semantic no-op');
select is((select count(*) from atum_private.company_admin_audit where company=current_setting('a.company')::uuid
  and event='avatar'),2::bigint,'the semantic no-op still leaves its requested audit receipt');
select is(pg_temp.err(format('select atum.company_set_avatar(%L,%L,%L)',current_setting('a.owner'),
  current_setting('a.company'),jsonb_build_object('requestId',current_setting('a.request')::uuid,
    'operation','set_avatar','avatarUri','mxc://matrix.atum.app/different'))),
  'PT409/matrix_request_conflict/','changed input cannot reuse an idempotency key');
select is(pg_temp.err(format('select atum.company_set_avatar(%L,%L,%L)',current_setting('a.member'),
  current_setting('a.company'),jsonb_build_object('requestId',gen_random_uuid(),'operation','set_avatar',
    'avatarUri','mxc://matrix.atum.app/member'))),'P0001/matrix_denied/',
  'an ordinary active member cannot set the company avatar');
select is(pg_temp.err(format('select atum.company_set_avatar(%L,%L,%L)',current_setting('a.outsider'),
  current_setting('a.company'),jsonb_build_object('requestId',gen_random_uuid(),'operation','set_avatar',
    'avatarUri','mxc://matrix.atum.app/outsider'))),'P0001/matrix_denied/',
  'a non-member learns no company avatar state');
select is(pg_temp.err(format('select atum.company_set_avatar(%L,%L,%L)',current_setting('a.owner'),
  current_setting('a.company'),jsonb_build_object('requestId',gen_random_uuid(),'operation','set_avatar',
    'avatarUri','https://cdn.atum.app/logo.png'))),'P0001/matrix_invalid/',
  'the platform refuses HTTP URLs and accepts only uploaded MXC media');

select is((atum.company_set_avatar(current_setting('a.admin')::uuid,current_setting('a.company')::uuid,
  jsonb_build_object('requestId','31700000-0000-4000-8000-000000000003'::uuid,'operation','set_avatar',
    'avatarUri','mxc://matrix.atum.app/company-logo-two'))#>>'{avatarRevision}'),'2',
  'an active admin may update the company avatar');
select is((select count(*) from jsonb_array_elements(atum.company_channel_work_v11(
  current_setting('a.controller')::uuid,repeat('c',64),null,null,null)->'channels') item
  where item->>'channelId'=current_setting('a.channel')),1::bigint,
  'an avatar revision queues the protected default channel for manager reconciliation');
select is((atum_private.company_channel_room_projection(current_setting('a.company')::uuid,
  current_setting('a.channel')::uuid)->>'state'),'reconciling',
  '#chung is not reported ready before its avatar revision is acknowledged');

select set_config('a.plan',atum.company_room_target_plan_v13(current_setting('a.controller')::uuid,repeat('c',64),
  current_setting('a.company')::uuid,jsonb_build_object('kind','channel','channelId',current_setting('a.channel')::uuid),1)::text,true);
select is(current_setting('a.plan')::jsonb#>>'{metadata,avatarUri}','mxc://matrix.atum.app/company-logo-two',
  'manager plan carries the durable company MXC URI');
select is(current_setting('a.plan')::jsonb#>>'{metadata,avatarRevision}','2',
  'manager plan carries the exact company avatar revision');
select ok(not (atum.company_room_target_plan_v12(current_setting('a.controller')::uuid,repeat('c',64),
  current_setting('a.company')::uuid,jsonb_build_object('kind','channel','channelId',current_setting('a.channel')::uuid),1)
  ->'metadata' ? 'avatarUri'),'the frozen 1.2 manager plan remains byte-closed');
select is(pg_temp.err('select pg_temp.reconcile_avatar(1)'),
  'PT409/stale_plan/','the manager cannot acknowledge a stale avatar write');
select is((pg_temp.reconcile_avatar(2)->>'state'),'complete',
  'the exact manager avatar acknowledgement completes channel reconciliation');
select is((select reconciled_avatar_revision from atum_private.company_channel_rooms
  where company=current_setting('a.company')::uuid and channel=current_setting('a.channel')::uuid),2::bigint,
  'the exact manager witness is durable');
select is((atum_private.company_channel_room_projection(current_setting('a.company')::uuid,
  current_setting('a.channel')::uuid)->>'state'),'ready','#chung is ready after the exact avatar witness');

select set_config('a.channel_generation',(select generation::text from atum_private.company_channels
  where company=current_setting('a.company')::uuid and id=current_setting('a.channel')::uuid),true);
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('a.owner'),
  current_setting('a.company'),current_setting('a.channel'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','update_metadata','expectedChannelGeneration',current_setting('a.channel_generation')::bigint,
    'topic','A durable company description')),'owner sets the company description through #chung metadata');
select is((select topic from atum_private.company_channels where company=current_setting('a.company')::uuid
  and id=current_setting('a.channel')::uuid),'A durable company description',
  'the description is durable in the default channel topic');
select is((atum.company_room_target_plan_v13(current_setting('a.controller')::uuid,repeat('c',64),
  current_setting('a.company')::uuid,jsonb_build_object('kind','channel','channelId',current_setting('a.channel')::uuid),1)
  #>>'{metadata,topic}'),'A durable company description',
  'the room manager receives the same durable #chung topic');

select * from finish();
rollback;
