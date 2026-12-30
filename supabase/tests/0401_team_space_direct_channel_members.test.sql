-- 0278: company-workspace/1.4 channel visibility and admission authority.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
create role team_space_0278_public_probe nologin;
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error'; exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;
create function pg_temp.reconcile_channel(p_company uuid,p_channel uuid,p_witness boolean default true)
returns jsonb language plpgsql as $$
declare v_plan jsonb; v_invited jsonb; v_banned jsonb; v_possible jsonb;
begin
  v_plan:=atum.company_channel_room_plan_v11(current_setting('s.controller')::uuid,repeat('c',64),
    p_company,p_channel,1);
  select coalesce(jsonb_agg(to_jsonb(e->>'memberRef') order by e->>'memberRef'),'[]'::jsonb)
    into v_invited from jsonb_array_elements(v_plan->'desiredRecipients') e;
  select coalesce(jsonb_agg(to_jsonb(e->>'memberRef') order by e->>'memberRef'),'[]'::jsonb)
    into v_banned from jsonb_array_elements(v_plan->'exclusions') e where e ? 'userId';
  select case when p_witness then coalesce(jsonb_agg(to_jsonb(e->>'userId') order by e->>'userId'),'[]'::jsonb)
    else '[]'::jsonb end into v_possible from jsonb_array_elements(v_plan->'possibleGrants') e;
  return atum.company_channel_room_reconciled_v11(current_setting('s.controller')::uuid,repeat('c',64),
    p_company,p_channel,jsonb_build_object('schemaVersion',2,'companyId',p_company,'channelId',p_channel,
      'planGeneration',(v_plan->>'planGeneration')::bigint,'invitedMemberRefs',v_invited,
      'bannedMemberRefs',v_banned,'witnessedPossibleGrantUserIds',v_possible,
      'metadataRevision',(v_plan#>>'{metadata,metadataRevision}')::bigint,'policyWitness',repeat('a',64),
      'fence',jsonb_build_object('assignmentEpoch',1,'holderId',current_setting('s.holder')::uuid,
        'leaseToken',current_setting('s.lease'))));
end $$;

select set_config('s.issuer','https://channel-v14.test/'||gen_random_uuid(),true);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'owner')->>'principal',true);
select set_config('s.member',atum.matrix_resolve_principal(current_setting('s.issuer'),'member')->>'principal',true);
select set_config('s.other',atum.matrix_resolve_principal(current_setting('s.issuer'),'other')->>'principal',true);
select set_config('s.later',atum.matrix_resolve_principal(current_setting('s.issuer'),'later')->>'principal',true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('channel_member','assigned',current_setting('s.member')::uuid,1,1),
  ('channel_other','assigned',current_setting('s.other')::uuid,1,1),
  ('channel_later','assigned',current_setting('s.later')::uuid,1,1);
insert into atum_private.company_creation_allowlist(principal,note) values(current_setting('s.owner')::uuid,'0278');
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Channels 1.4'))#>>'{company,id}'),true);

-- Admit two members through the current 1.3 lifecycle.
select set_config('s.member_inv',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
  'memberHandle','channel_member','role','member'))#>>'{invitation,id}'),true);
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting('s.member'),
  'invitation-accept',current_setting('s.company'),current_setting('s.member_inv'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept')),'member accepts company invitation');
select set_config('s.other_inv',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
  'memberHandle','channel_other','role','member'))#>>'{invitation,id}'),true);
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting('s.other'),
  'invitation-accept',current_setting('s.company'),current_setting('s.other_inv'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept')),'second member accepts company invitation');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('s.owner'),
  current_setting('s.issuer'),'owner','@owner:channel-v14.test'),'owner receives one Matrix identity');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('s.member'),
  current_setting('s.issuer'),'member','@member:channel-v14.test'),'member receives one Matrix identity');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('s.other'),
  current_setting('s.issuer'),'other','@other:channel-v14.test'),'other member receives one Matrix identity');
select set_config('s.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('s.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('s.controller')::uuid,repeat('c',64));
select lives_ok(format('select atum.company_channel_manager_assign(%L,%L,%L,%L,%L)',
  current_setting('s.controller'),repeat('c',64),current_setting('s.issuer'),'CHANNELV14MANAGER',
  '@manager:channel-v14.test'),'room manager is assigned for witness tests');
select set_config('s.executor',(select executor::text from atum_private.company_channel_manager where singleton),true);
select set_config('s.holder',gen_random_uuid()::text,true);
select set_config('s.lease',atum.company_channel_manager_controller(current_setting('s.controller')::uuid,repeat('c',64),
  current_setting('s.executor')::uuid,jsonb_build_object('operation','lease-acquire','holderId',
    current_setting('s.holder')::uuid,'assignmentEpoch',1))#>>'{leaseToken}',true);


create function pg_temp.cmd(op text, refs jsonb default '[]', ch uuid default null, actor uuid default current_setting('s.owner')::uuid,
  req uuid default gen_random_uuid(), gen bigint default 1) returns jsonb language sql as $$
 select atum.company_channel_command_v15(actor,current_setting('s.company')::uuid,ch,
  case when op in ('public','private') then jsonb_build_object('requestId',req,'operation','create','displayName',req::text,
   'visibility',op,'initialMemberRefs',refs)
  else jsonb_build_object('requestId',req,'operation','add','memberRef',refs->>0,'expectedChannelGeneration',gen) end)
$$;
select set_config('s.ref',atum_private.company_member_ref(current_setting('s.company')::uuid,current_setting('s.member')::uuid),true);
select set_config('s.other_ref',atum_private.company_member_ref(current_setting('s.company')::uuid,current_setting('s.other')::uuid),true);
select set_config('s.request',gen_random_uuid()::text,true);
select set_config('s.public',pg_temp.cmd('public',jsonb_build_array(current_setting('s.ref')),null,
  current_setting('s.owner')::uuid,current_setting('s.request')::uuid)::text,true);
select set_config('s.channel',current_setting('s.public')::jsonb->>'channelId',true);
select is(current_setting('s.public')::jsonb->>'schemaVersion','6','new response version');
select is(jsonb_array_length(current_setting('s.public')::jsonb->'admissions'),2,'public create admits creator and selected member');
select ok(atum_private.company_channel_audience(current_setting('s.member')::uuid,current_setting('s.company')::uuid,
  current_setting('s.channel')::uuid),'public selected member has immediate authority');
select is(pg_temp.cmd('public',jsonb_build_array(current_setting('s.ref')),null,current_setting('s.owner')::uuid,
  current_setting('s.request')::uuid),jsonb_set(current_setting('s.public')::jsonb,'{replayed}','true'),'create replay returns same channel and admissions');
select alike(pg_temp.err(format('select pg_temp.cmd(%L,%L,null,%L,%L)','private',jsonb_build_array(current_setting('s.ref')),
  current_setting('s.owner'),current_setting('s.request'))),'PT409/%','changed replay conflicts');
select set_config('s.private',pg_temp.cmd('private',jsonb_build_array(current_setting('s.ref')))::text,true);
select is(jsonb_array_length(current_setting('s.private')::jsonb->'admissions'),2,'private create admits two without invitation');
select is((select count(*)::int from atum_private.company_channel_invitations where channel=(current_setting('s.private')::jsonb->>'channelId')::uuid),0,
  'direct create produces no consent invitation');
select is((select count(*)::int from jsonb_array_elements(atum.company_channel_room_plan_v11(current_setting('s.controller')::uuid,
  repeat('c',64),current_setting('s.company')::uuid,(current_setting('s.private')::jsonb->>'channelId')::uuid,1)->'desiredRecipients')),2,
  'existing Matrix room plan contains both active admissions');
select set_config('s.add_request',gen_random_uuid()::text,true);
select set_config('s.add',pg_temp.cmd('add',jsonb_build_array(current_setting('s.other_ref')),current_setting('s.channel')::uuid,
  current_setting('s.owner')::uuid,current_setting('s.add_request')::uuid)::text,true);
select is(current_setting('s.add')::jsonb#>>'{admissions,0,state}','active','public add is active immediately');
select is(pg_temp.cmd('add',jsonb_build_array(current_setting('s.other_ref')),current_setting('s.channel')::uuid,
  current_setting('s.owner')::uuid,current_setting('s.add_request')::uuid),jsonb_set(current_setting('s.add')::jsonb,'{replayed}','true'),'add replays before generation guard');
select alike(pg_temp.err(format('select pg_temp.cmd(%L,%L,%L)','add',jsonb_build_array(current_setting('s.ref')),current_setting('s.channel'))),
  'PT409/%','stale generation refused');
do $$ begin
  if exists(select 1 from information_schema.columns where table_schema='atum_private'
    and table_name='company_workspaces' and column_name='public_channel_membership_policy') then
    execute 'update atum_private.company_workspaces set public_channel_membership_policy=''admins'' where principal=$1'
      using current_setting('s.company')::uuid;
  end if;
end $$;
select alike(pg_temp.err(format('select pg_temp.cmd(%L,%L,%L,%L,gen_random_uuid(),2)','add',jsonb_build_array(current_setting('s.ref')),
  current_setting('s.channel'),current_setting('s.other'))),'P0001/matrix_denied/%','restricted ordinary admitted member cannot manage additions');
do $$ begin
  if exists(select 1 from information_schema.columns where table_schema='atum_private'
    and table_name='company_workspaces' and column_name='public_channel_membership_policy') then
    execute 'update atum_private.company_workspaces set public_channel_membership_policy=''members'' where principal=$1'
      using current_setting('s.company')::uuid;
  end if;
end $$;
select alike(pg_temp.err(format('select pg_temp.cmd(%L,%L)','private',jsonb_build_array(repeat('z',43)))),'P0001/channel_unavailable/%','unknown company member refused');
select alike(pg_temp.err(format('select pg_temp.cmd(%L,%L)','private',jsonb_build_array(current_setting('s.ref'),current_setting('s.ref')))),
  'P0001/matrix_invalid/%','duplicate picks refused');
update atum_private.company_workspaces set channel_creation_policy='admins_only' where principal=current_setting('s.company')::uuid;
select alike(pg_temp.err(format('select pg_temp.cmd(%L,%L,null,%L)','public','[]',current_setting('s.member'))),
  'P0001/channel_creation_restricted/%','company creation policy enforced');
select lives_ok('select pg_temp.cmd(''private'')','owner allowed under admins-only policy');
-- Legacy invitation workflow is preserved, including acceptance.
select set_config('s.inv',(atum.company_channel_command_v14(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
 (current_setting('s.private')::jsonb->>'channelId')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'operation','invite',
 'memberRef',current_setting('s.other_ref'),'expectedChannelGeneration',1)))::text,true);
select is(current_setting('s.inv')::jsonb#>>'{invitation,state}','pending','old invite still returns pending');
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.other'),current_setting('s.company'),
 current_setting('s.private')::jsonb->>'channelId',jsonb_build_object('requestId',gen_random_uuid(),'operation','accept',
 'expectedChannelGeneration',2,'expectedAdmissionGeneration',1)),'old invitation can still be accepted');
-- Adding an already invited person cancels the stale invitation before admission.
select set_config('s.empty',pg_temp.cmd('private')::text,true);
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.owner'),current_setting('s.company'),
 current_setting('s.empty')::jsonb->>'channelId',jsonb_build_object('requestId',gen_random_uuid(),'operation','invite',
 'memberRef',current_setting('s.ref'),'expectedChannelGeneration',1)),'invite before direct add');
select lives_ok(format('select pg_temp.cmd(%L,%L,%L,%L,gen_random_uuid(),2)','add',jsonb_build_array(current_setting('s.ref')),
 current_setting('s.empty')::jsonb->>'channelId',current_setting('s.owner')),'private direct add promotes invite');
select is((select state from atum_private.company_channel_invitations where channel=(current_setting('s.empty')::jsonb->>'channelId')::uuid),
 'cancelled','old invitation cannot later revoke direct membership');
select ok(not has_function_privilege('authenticated','atum.company_channel_command_v15(uuid,uuid,uuid,jsonb)','execute'),'new RPC remains service-only');

select is((select count(*)::int from jsonb_array_elements(atum.company_channel_room_plan_v11(current_setting('s.controller')::uuid,
 repeat('c',64),current_setting('s.company')::uuid,current_setting('s.channel')::uuid,1)->'desiredRecipients')),3,
 'public create and add reach the existing Matrix reconciler');
-- All-or-nothing creation: even a valid pick before an invalid one leaves no channel.
select set_config('s.before',(select count(*)::text from atum_private.company_channels where company=current_setting('s.company')::uuid),true);
select alike(pg_temp.err(format('select pg_temp.cmd(%L,%L)','private',jsonb_build_array(current_setting('s.ref'),repeat('q',43)))),
 'P0001/channel_unavailable/%','mixed valid and invalid picks fail atomically');
select is((select count(*)::text from atum_private.company_channels where company=current_setting('s.company')::uuid),
 current_setting('s.before'),'failed selection leaves no channel');
update atum_private.company_memberships set role='admin' where company=current_setting('s.company')::uuid and member=current_setting('s.other')::uuid;
select lives_ok(format('select pg_temp.cmd(%L,%L,%L,%L,gen_random_uuid(),2)','add',jsonb_build_array(current_setting('s.ref')),
 current_setting('s.channel'),current_setting('s.other')),'admitted company admin can add');
select lives_ok(format('select pg_temp.cmd(%L,%L,null,%L)','private','[]',current_setting('s.other')),'admin respects admins-only creation policy');
update atum_private.company_channels set state='archived',archived_at=clock_timestamp() where id=current_setting('s.channel')::uuid;
select alike(pg_temp.err(format('select pg_temp.cmd(%L,%L,%L,%L,gen_random_uuid(),3)','add',jsonb_build_array(current_setting('s.ref')),
 current_setting('s.channel'),current_setting('s.owner'))),'PT409/channel_archived/%','archived channel refuses additions');
update atum_private.company_channels set state='active',archived_at=null where id=current_setting('s.channel')::uuid;
update atum_private.company_channel_admissions set state='revoking',revoke_reason='removed'
 where channel=current_setting('s.channel')::uuid and member=current_setting('s.member')::uuid;
select alike(pg_temp.err(format('select pg_temp.cmd(%L,%L,%L,%L,gen_random_uuid(),3)','add',jsonb_build_array(current_setting('s.ref')),
 current_setting('s.channel'),current_setting('s.owner'))),'PT409/admission_generation_conflict/%','unfinished removal cannot be reversed');
update atum_private.company_memberships set state='revoking' where company=current_setting('s.company')::uuid and member=current_setting('s.member')::uuid;
select alike(pg_temp.err(format('select pg_temp.cmd(%L,%L)','public',jsonb_build_array(current_setting('s.ref')))),
 'P0001/channel_unavailable/%','known reference for non-current member refused');
select alike(pg_temp.err(format('select pg_temp.cmd(%L,%L,null,%L,%L)','public',jsonb_build_array(current_setting('s.ref')),
 current_setting('s.member'),current_setting('s.request'))),'P0001/matrix_denied/%','removed actor cannot replay create');
select * from finish();
rollback;
