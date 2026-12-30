begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create role room_mentions_0344_probe nologin;
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error'; exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;
create function pg_temp.ack(p_users jsonb) returns jsonb language plpgsql as $$
declare p jsonb;i jsonb;b jsonb;g jsonb;
begin
  p:=atum.company_room_target_plan_v14(current_setting('m.controller')::uuid,repeat('c',64),
    current_setting('m.company')::uuid,jsonb_build_object('kind','channel','channelId',current_setting('m.channel')::uuid),1);
  select coalesce(jsonb_agg(to_jsonb(e->>'memberRef') order by e->>'memberRef'),'[]') into i
    from jsonb_array_elements(p->'desiredRecipients') e;
  select coalesce(jsonb_agg(to_jsonb(e->>'memberRef') order by e->>'memberRef'),'[]') into b
    from jsonb_array_elements(p->'exclusions') e where e ? 'userId';
  select coalesce(jsonb_agg(to_jsonb(e->>'userId') order by e->>'userId'),'[]') into g
    from jsonb_array_elements(p->'possibleGrants') e;
  return atum.company_room_target_reconciled_v14(current_setting('m.controller')::uuid,repeat('c',64),
    current_setting('m.company')::uuid,jsonb_build_object('kind','channel','channelId',current_setting('m.channel')::uuid),
    jsonb_build_object('schemaVersion',5,'companyId',current_setting('m.company')::uuid,
      'target',jsonb_build_object('kind','channel','channelId',current_setting('m.channel')::uuid),
      'planGeneration',(p->>'planGeneration')::bigint,'invitedMemberRefs',i,'bannedMemberRefs',b,
      'witnessedPossibleGrantUserIds',g,'metadataRevision',(p#>>'{metadata,metadataRevision}')::bigint,
      'avatarRevision',(p#>>'{metadata,avatarRevision}')::bigint,'roomMentionUserIds',p_users,
      'policyWitness',repeat('a',64),'fence',jsonb_build_object('assignmentEpoch',1,
        'holderId',current_setting('m.holder')::uuid,'leaseToken',current_setting('m.lease'))));
end $$;

select set_config('m.issuer','https://room-mentions.test/'||gen_random_uuid(),true);
select set_config('m.owner',atum.matrix_resolve_principal(current_setting('m.issuer'),'owner')->>'principal',true);
select set_config('m.admin',atum.matrix_resolve_principal(current_setting('m.issuer'),'admin')->>'principal',true);
select set_config('m.member',atum.matrix_resolve_principal(current_setting('m.issuer'),'member')->>'principal',true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('mentions_admin','assigned',current_setting('m.admin')::uuid,1,1),
  ('mentions_member','assigned',current_setting('m.member')::uuid,1,1);
select set_config('m.company',(atum.company_workspace_command_v11(current_setting('m.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Mentions Company'))#>>'{company,id}'),true);
select set_config('m.channel',(select id::text from atum_private.company_channels
  where company=current_setting('m.company')::uuid and system_key='default'),true);

select set_config('m.admin_inv',(atum.company_admin_command(current_setting('m.owner')::uuid,'invitation-create',
  current_setting('m.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','mentions_admin','role','admin'))#>>'{invitation,id}'),true);
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting('m.admin'),
  'invitation-accept',current_setting('m.company'),current_setting('m.admin_inv'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept')),'admin accepts');
select set_config('m.member_inv',(atum.company_admin_command(current_setting('m.owner')::uuid,'invitation-create',
  current_setting('m.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','mentions_member','role','member'))#>>'{invitation,id}'),true);
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting('m.member'),
  'invitation-accept',current_setting('m.company'),current_setting('m.member_inv'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept')),'member accepts');

select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('m.owner'),
  current_setting('m.issuer'),'owner','@owner:room-mentions.test'),'owner mapping');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('m.admin'),
  current_setting('m.issuer'),'admin','@admin:room-mentions.test'),'admin mapping');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('m.member'),
  current_setting('m.issuer'),'member','@member:room-mentions.test'),'member mapping');

select set_config('m.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('m.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('m.controller')::uuid,repeat('c',64));
select lives_ok(format('select atum.company_channel_manager_assign(%L,%L,%L,%L,%L)',
  current_setting('m.controller'),repeat('c',64),current_setting('m.issuer'),'MENTIONSMANAGER',
  '@manager:room-mentions.test'),'manager assigned');
select set_config('m.executor',(select executor::text from atum_private.company_channel_manager where singleton),true);
select set_config('m.holder',gen_random_uuid()::text,true);
select set_config('m.lease',atum.company_channel_manager_controller(current_setting('m.controller')::uuid,repeat('c',64),
  current_setting('m.executor')::uuid,jsonb_build_object('operation','lease-acquire','holderId',
    current_setting('m.holder')::uuid,'assignmentEpoch',1))#>>'{leaseToken}',true);
update atum_private.company_channels set state='active' where id=current_setting('m.channel')::uuid;
update atum_private.company_channel_rooms set create_attempted=true,room='!chung:room-mentions.test',
  room_digest=repeat('1',64) where company=current_setting('m.company')::uuid
    and channel=current_setting('m.channel')::uuid;

select has_function('atum','company_room_target_plan_v14',array['uuid','text','uuid','jsonb','bigint'],
  'plan 1.4 exists');
select has_function('atum','company_room_target_reconciled_v14',array['uuid','text','uuid','jsonb','jsonb'],
  'plan 1.4 acknowledgement exists');
select is(has_function_privilege('service_role','atum.company_room_target_plan_v14(uuid,text,uuid,jsonb,bigint)','EXECUTE'),
  true,'service role may read the controller plan');
select is(has_function_privilege('authenticated','atum.company_room_target_plan_v14(uuid,text,uuid,jsonb,bigint)','EXECUTE'),
  false,'members cannot call the controller plan');
select is(has_function_privilege('room_mentions_0344_probe','atum.company_room_target_reconciled_v14(uuid,text,uuid,jsonb,jsonb)','EXECUTE'),
  false,'PUBLIC cannot acknowledge room policy');

select set_config('m.plan',atum.company_room_target_plan_v14(current_setting('m.controller')::uuid,repeat('c',64),
  current_setting('m.company')::uuid,jsonb_build_object('kind','channel','channelId',current_setting('m.channel')::uuid),1)::text,true);
select is(current_setting('m.plan')::jsonb->>'schemaVersion','5','plan negotiates schema 5');
select is(current_setting('m.plan')::jsonb->'roomMentionUserIds',
  jsonb_build_array('@admin:room-mentions.test','@owner:room-mentions.test'),
  'only current company admins and the channel owner may mention the room');
select ok(not (atum.company_room_target_plan_v13(current_setting('m.controller')::uuid,repeat('c',64),
  current_setting('m.company')::uuid,jsonb_build_object('kind','channel','channelId',current_setting('m.channel')::uuid),1)
  ? 'roomMentionUserIds'),'the frozen 1.3 plan stays byte-closed');
select is(pg_temp.err('select pg_temp.ack(''[]''::jsonb)'),
  'PT409/stale_plan/','the manager cannot acknowledge a different power set');
select is(pg_temp.ack(current_setting('m.plan')::jsonb->'roomMentionUserIds')->>'state','complete',
  'the exact read-back power set completes reconciliation');

select set_config('m.admin_ref',atum_private.company_member_ref(current_setting('m.company')::uuid,
  current_setting('m.admin')::uuid),true);
select set_config('m.generation',(select generation::text from atum_private.company_workspaces
  where principal=current_setting('m.company')::uuid),true);
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,null,%L)',current_setting('m.owner'),'role-change',
  current_setting('m.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberRef',current_setting('m.admin_ref'),
    'role','member','expectedAuthorityGeneration',current_setting('m.generation')::bigint)),'owner demotes the admin');
select is(atum.company_room_target_plan_v14(current_setting('m.controller')::uuid,repeat('c',64),
  current_setting('m.company')::uuid,jsonb_build_object('kind','channel','channelId',current_setting('m.channel')::uuid),1)
  ->'roomMentionUserIds',jsonb_build_array('@owner:room-mentions.test'),
  'a demoted admin loses room mention power in the next plan');
select is((select count(*) from jsonb_array_elements(atum.company_channel_work_v11(
  current_setting('m.controller')::uuid,repeat('c',64),null,null,null)->'channels') item
  where item->>'channelId'=current_setting('m.channel')),1::bigint,
  'the authority generation queues power reconciliation');

select * from finish();
rollback;
