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
update atum_private.company_workspaces set public_channel_membership_policy='admins' where principal=current_setting('s.company')::uuid;
select alike(pg_temp.err(format('select pg_temp.cmd(%L,%L,%L,%L,gen_random_uuid(),2)','add',jsonb_build_array(current_setting('s.ref')),
  current_setting('s.channel'),current_setting('s.other'))),'P0001/matrix_denied/%','admins policy denies ordinary admitted member');
update atum_private.company_workspaces set public_channel_membership_policy='members' where principal=current_setting('s.company')::uuid;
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

-- Policy profile round trips and add rules for both visibility classes.
update atum_private.company_memberships set state='active',role='member'
 where company=current_setting('s.company')::uuid and member in (current_setting('s.member')::uuid,current_setting('s.other')::uuid);
create function pg_temp.policy(actor uuid default current_setting('s.owner')::uuid,
  pub text default 'members', priv text default 'members', req uuid default gen_random_uuid(), gen bigint default null)
returns jsonb language sql as $$
 select atum.company_admin_command_policy_v11(actor,'policy-update',current_setting('s.company')::uuid,null,
  jsonb_build_object('requestId',req,'policy',jsonb_build_object('channelCreation','members',
    'publicChannelMembership',pub,'privateChannelMembership',priv),'expectedAuthorityGeneration',
    coalesce(gen,(select generation from atum_private.company_workspaces where principal=current_setting('s.company')::uuid))))
$$;
select is(atum.company_admin_command_policy_v11(current_setting('s.member')::uuid,'read',current_setting('s.company')::uuid,null,'{}')
  #>>'{company,policy,privateChannelMembership}','members','existing company defaults private to members');
select is(atum.company_admin_command_policy_v11(current_setting('s.member')::uuid,'read',current_setting('s.company')::uuid,null,'{}')
  #>>'{company,policy,publicChannelMembership}','members','existing company defaults public to members');
select alike(pg_temp.err('select pg_temp.policy(current_setting(''s.member'')::uuid)'),
  'P0001/matrix_denied/%','member cannot update company policy');
select alike(pg_temp.err('select pg_temp.policy(pub=>''bogus'')'),'P0001/matrix_invalid/%','invalid enum refused');
select alike(pg_temp.err('select pg_temp.policy(gen=>999999)'),'PT409/owner_generation_conflict/%','stale authority refused');
select set_config('s.preq',gen_random_uuid()::text,true);
select set_config('s.policy',pg_temp.policy(req=>current_setting('s.preq')::uuid)::text,true);
select is(pg_temp.policy(req=>current_setting('s.preq')::uuid,gen=>(current_setting('s.policy')::jsonb->>'authorityGeneration')::bigint-1),jsonb_set(current_setting('s.policy')::jsonb,'{replayed}','true'),
 'exact policy receipt replays across generation changes');
select alike(pg_temp.err('select pg_temp.policy(pub=>''admins'',req=>current_setting(''s.preq'')::uuid)'),
 'PT409/invitation_changed_input/%','changed policy bytes conflict');
select ok(not has_function_privilege('authenticated','atum.company_admin_command_policy_v11(uuid,text,uuid,uuid,jsonb)','execute'),
 'policy entry is service only');
create function pg_temp.add_current(ch uuid, actor uuid, req uuid default gen_random_uuid()) returns jsonb language sql as $$
 select pg_temp.cmd('add',jsonb_build_array(current_setting('s.other_ref')),ch,actor,req,
   (select generation from atum_private.company_channels where id=ch))
$$;
select set_config('s.pub2',pg_temp.cmd('public',jsonb_build_array(current_setting('s.ref')))::text,true);
select set_config('s.priv2',pg_temp.cmd('private',jsonb_build_array(current_setting('s.ref')))::text,true);
select lives_ok('select pg_temp.add_current((current_setting(''s.pub2'')::jsonb->>''channelId'')::uuid,current_setting(''s.member'')::uuid)',
 'public channel member directly adds by default');
select lives_ok('select pg_temp.add_current((current_setting(''s.priv2'')::jsonb->>''channelId'')::uuid,current_setting(''s.member'')::uuid)',
 'private channel member directly adds by default');
select set_config('s.lonely',pg_temp.cmd('private')::text,true);
select set_config('s.lonely_pub',pg_temp.cmd('public')::text,true);
select alike(pg_temp.err('select pg_temp.add_current((current_setting(''s.lonely'')::jsonb->>''channelId'')::uuid,current_setting(''s.member'')::uuid)'),
 'P0001/channel_unavailable/%','private nonmember denied without revealing channel');
select alike(pg_temp.err('select pg_temp.add_current((current_setting(''s.lonely_pub'')::jsonb->>''channelId'')::uuid,current_setting(''s.member'')::uuid)'),
 'P0001/channel_unavailable/%','public nonmember cannot add either');
select lives_ok('select pg_temp.policy(pub=>''admins'',priv=>''members'')','owner restricts public independently');
select alike(pg_temp.err('select pg_temp.add_current((current_setting(''s.pub2'')::jsonb->>''channelId'')::uuid,current_setting(''s.member'')::uuid)'),
 'P0001/matrix_denied/%','public admins policy denies ordinary channel member');
select set_config('s.replay',gen_random_uuid()::text,true);
select lives_ok('select pg_temp.add_current((current_setting(''s.priv2'')::jsonb->>''channelId'')::uuid,current_setting(''s.member'')::uuid,current_setting(''s.replay'')::uuid)',
 'private remains members while public restricted');
select lives_ok('select pg_temp.policy(pub=>''admins'',priv=>''admins'')','owner restricts private');
select alike(pg_temp.err('select pg_temp.add_current((current_setting(''s.priv2'')::jsonb->>''channelId'')::uuid,current_setting(''s.member'')::uuid)'),
 'P0001/matrix_denied/%','private admins policy denies ordinary channel member');
-- A replay uses its original expected generation, not the current one.
select alike(pg_temp.err(format('select pg_temp.cmd(%L,%L,%L,%L,%L,2)','add',jsonb_build_array(current_setting('s.other_ref')),
 current_setting('s.priv2')::jsonb->>'channelId',current_setting('s.member'),current_setting('s.replay'))),
 'P0001/matrix_denied/%','tightened policy denies prior member receipt replay');
select lives_ok('select pg_temp.add_current((current_setting(''s.priv2'')::jsonb->>''channelId'')::uuid,current_setting(''s.owner'')::uuid)',
 'creator can add under admins policy');
update atum_private.company_memberships set role='admin'
 where company=current_setting('s.company')::uuid and member=current_setting('s.member')::uuid;
select lives_ok('select pg_temp.add_current((current_setting(''s.lonely'')::jsonb->>''channelId'')::uuid,current_setting(''s.member'')::uuid)',
 'company admin can add without joining private channel');
select lives_ok('select pg_temp.add_current((current_setting(''s.lonely_pub'')::jsonb->>''channelId'')::uuid,current_setting(''s.member'')::uuid)',
 'company admin can add without joining public channel');
select lives_ok('select pg_temp.policy(current_setting(''s.member'')::uuid)','company admin updates policy');
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,null,%L)',current_setting('s.owner'),'policy-update',current_setting('s.company'),
 jsonb_build_object('requestId',gen_random_uuid(),'policy',jsonb_build_object('channelCreation','admins_only'),
 'expectedAuthorityGeneration',(select generation from atum_private.company_workspaces where principal=current_setting('s.company')::uuid))),
 'legacy policy update still works');
select is((select public_channel_membership_policy from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),
 'members','legacy write preserves membership policy');
select ok(not (atum.company_admin_command(current_setting('s.owner')::uuid,'read',current_setting('s.company')::uuid,null,'{}')
 #>'{company,policy}') ? 'publicChannelMembership','legacy read remains frozen');


select set_config('s.creator_channel',pg_temp.cmd('private','[]',null,current_setting('s.member')::uuid)::text,true);
update atum_private.company_memberships set role='member' where company=current_setting('s.company')::uuid and member=current_setting('s.member')::uuid;
select lives_ok('select pg_temp.policy(priv=>''admins'')','owner restricts private before creator test');
select lives_ok('select pg_temp.add_current((current_setting(''s.creator_channel'')::jsonb->>''channelId'')::uuid,current_setting(''s.member'')::uuid)',
 'ordinary admitted creator can add under admins policy');
update atum_private.company_channel_admissions set state='revoking',revoke_reason='left'
 where channel=(current_setting('s.creator_channel')::jsonb->>'channelId')::uuid and member=current_setting('s.member')::uuid;
select alike(pg_temp.err('select pg_temp.add_current((current_setting(''s.creator_channel'')::jsonb->>''channelId'')::uuid,current_setting(''s.member'')::uuid)'),
 'P0001/channel_unavailable/%','departing creator cannot add under admins policy');
select * from finish();
rollback;
