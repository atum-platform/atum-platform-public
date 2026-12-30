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

select has_function('atum','company_channel_read_v14',array['uuid','text','uuid','uuid'],'the 1.4 read RPC exists');
select has_function('atum','company_channel_command_v14',array['uuid','uuid','uuid','jsonb'],'the 1.4 command RPC exists');
select has_function('atum','company_channel_room_plan_v11',array['uuid','text','uuid','uuid','bigint'],
  'the admission-scoped room-plan RPC exists');
select has_function('atum','company_channel_room_reconciled_v11',array['uuid','text','uuid','uuid','jsonb'],
  'the target-witness reconciliation RPC exists');
select has_function('atum','company_channel_manager_term_check',array['uuid','text','uuid','bigint','uuid','text'],
  'the Shell can verify and strip the manager fence before a pinned reconciliation RPC');
select has_function('atum','company_channel_room_lifecycle_v11',array['uuid','text','uuid','uuid','jsonb'],
  'the negotiated controller has a v1-shaped lifecycle RPC without the retired company-wide roster');
select has_function('atum','company_channel_work_v11',array['uuid','text','bigint','uuid','uuid'],
  'the negotiated controller work scan compares admission-scoped room state');
with expected(signature,service_execute) as (values
  ('atum_private.company_channel_visibility_normalize()',false),
  ('atum_private.company_channel_next_generation(uuid,uuid,uuid)',false),
  ('atum_private.company_channel_admit(uuid,uuid,uuid,text)',false),
  ('atum_private.company_channel_default_admission()',false),
  ('atum_private.company_channel_new_default_admission()',false),
  ('atum_private.company_channel_invitation_expire(uuid,uuid)',false),
  ('atum_private.company_channel_audience(uuid,uuid,uuid)',false),
  ('atum_private.company_channel_expected_members(uuid,uuid)',false),
  ('atum_private.company_channel_expected_exclusions(uuid,uuid)',false),
  ('atum_private.company_room_banned_member_refs(jsonb)',false),
  ('atum_private.company_channel_room_projection(uuid,uuid)',false),
  ('atum_private.company_channel_v14_projection(uuid,uuid,uuid)',false),
  ('atum_private.company_channel_v14_store(uuid,uuid,text,uuid,uuid,jsonb,jsonb)',false),
  ('atum_private.company_channel_legacy_projection(uuid,uuid,uuid)',false),
  ('atum_private.company_channel_lifecycle_context_v11(uuid,text,uuid,uuid)',false),
  ('atum_private.company_drive_authority(uuid,uuid,uuid,boolean)',false),
  ('atum_private.company_drive_authority_pre_0278(uuid,uuid,uuid,boolean)',false),
  ('atum.company_channel_command_pre_0278(uuid,text,uuid,uuid,jsonb)',false),
  ('atum.company_channel_command_v11_pre_0278(uuid,text,uuid,uuid,jsonb)',false),
  ('atum.company_member_removal_complete_pre_0278(uuid,text,uuid,uuid)',false),
  ('atum.company_channel_read_v14(uuid,text,uuid,uuid)',true),
  ('atum.company_channel_command_v14(uuid,uuid,uuid,jsonb)',true),
  ('atum.company_channel_command(uuid,text,uuid,uuid,jsonb)',true),
  ('atum.company_channel_command_v11(uuid,text,uuid,uuid,jsonb)',true),
  ('atum.company_channel_manager_term_check(uuid,text,uuid,bigint,uuid,text)',true),
  ('atum.company_channel_room_plan_v11(uuid,text,uuid,uuid,bigint)',true),
  ('atum.company_channel_room_lifecycle_v11(uuid,text,uuid,uuid,jsonb)',true),
  ('atum.company_channel_work_v11(uuid,text,bigint,uuid,uuid)',true),
  ('atum.company_channel_room_reconciled_v11(uuid,text,uuid,uuid,jsonb)',true),
  ('atum.company_member_removal_complete(uuid,text,uuid,uuid)',true)
), roles(role_name,role_label) as (values
  ('anon','anon'),('authenticated','authenticated'),
  ('team_space_0278_public_probe','PUBLIC'),('service_role','service_role')
)
select is(has_function_privilege(role_name,signature,'EXECUTE'),
  case when role_name='service_role' then service_execute else false end,
  signature||' EXECUTE for '||role_label) from expected cross join roles;
select is(atum_private.company_room_banned_member_refs(jsonb_build_array(
    jsonb_build_object('memberRef',repeat('A',43),'admissionEpoch',1,'userId','@old:example'),
    jsonb_build_object('memberRef',repeat('A',43),'admissionEpoch',2,'userId','@new:example'),
    jsonb_build_object('memberRef',repeat('B',43),'admissionEpoch',1))),
  jsonb_build_array(repeat('A',43)),'banned member refs deduplicate in first plan order like the controller');
select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_channel_admissions'::regclass,'atum_private.company_channel_invitations'::regclass,
  'atum_private.company_channel_v14_requests'::regclass)),'new channel authority tables have RLS');
select is((select count(*)::text from atum_private.company_channel_admissions a
  join atum_private.company_channels c on c.company=a.company and c.id=a.channel
  where a.company=current_setting('s.company')::uuid and c.system_key='default' and a.state='active'),'3',
  '#general auto-admits every accepted company member');
select is((atum.company_channel_read_v14(current_setting('s.member')::uuid,'browse',current_setting('s.company')::uuid,null)
  #>>'{channels,0,visibility}'),'public','existing company-wide channels migrate public');
set local role service_role;
select is((atum.company_channel_read_v14(current_setting('s.owner')::uuid,'browse',
  current_setting('s.company')::uuid,null)->>'schemaVersion'),'5',
  'service_role exercises the channel read RPC under its real role');
reset role;

select set_config('s.private',(atum.company_channel_command_v14(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'operation','create',
  'displayName','Secret','visibility','private','topic','Launch'))#>>'{channelId}'),true);
update atum_private.company_channels set state='active' where id=current_setting('s.private')::uuid;
update atum_private.company_channel_rooms set create_attempted=true,room='!private:channel-v14.test',
  room_digest=repeat('1',64) where channel=current_setting('s.private')::uuid;
select is((atum.company_channel_read_v14(current_setting('s.owner')::uuid,'read',current_setting('s.company')::uuid,
  current_setting('s.private')::uuid)#>>'{channel,ownerMemberRef}'),
  atum_private.company_member_ref(current_setting('s.company')::uuid,current_setting('s.owner')::uuid),
  'channel objects name the immutable creator member ref');
select is(pg_temp.err(format('select atum.company_channel_read_v14(%L,%L,%L,%L)',current_setting('s.member'),
  'read',current_setting('s.company'),current_setting('s.private'))),
  'P0001/channel_unavailable/','a guessed private channel discloses no metadata');

select set_config('s.member_ref',atum_private.company_member_ref(current_setting('s.company')::uuid,
  current_setting('s.member')::uuid),true);
select set_config('s.private_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.private')::uuid),true);
select set_config('s.channel_inv',(atum.company_channel_command_v14(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid,current_setting('s.private')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','invite','memberRef',current_setting('s.member_ref'),
    'expectedChannelGeneration',current_setting('s.private_gen')::bigint))#>>'{invitation,id}'),true);
select is((select state from atum_private.company_channel_admissions where company=current_setting('s.company')::uuid
  and channel=current_setting('s.private')::uuid and member=current_setting('s.member')::uuid),'invited',
  'private invitation creates an invited admission');
select set_config('s.invited_gen',(select generation::text from atum_private.company_channel_admissions
  where company=current_setting('s.company')::uuid and channel=current_setting('s.private')::uuid
    and member=current_setting('s.member')::uuid),true);
select set_config('s.private_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.private')::uuid),true);
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.member'),
  current_setting('s.company'),current_setting('s.private'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','accept','expectedChannelGeneration',current_setting('s.private_gen')::bigint,
    'expectedAdmissionGeneration',current_setting('s.invited_gen')::bigint)),
  'the invited member accepts with both generations');
select is((atum.company_channel_read_v14(current_setting('s.member')::uuid,'read',current_setting('s.company')::uuid,
  current_setting('s.private')::uuid)#>>'{selfAdmission,state}'),'active','accepted private admission can read the channel');
select is(pg_temp.err(format('select atum.company_channel_read_v14(%L,%L,%L,%L)',current_setting('s.member'),
  'members',current_setting('s.company'),current_setting('s.private'))),
  'no error','an admitted ordinary member reads admission generations under members policy');
-- Generations are concurrency tokens in the roster contract, including when
-- mutation is admin-restricted. Reading them does not authorize a mutation.
select is((select (m->>'admissionGeneration')::bigint from jsonb_array_elements(
  atum.company_channel_read_v14(current_setting('s.member')::uuid,'members',current_setting('s.company')::uuid,
    current_setting('s.private')::uuid)->'members') m
  where m->>'memberRef'=current_setting('s.member_ref')),
  (select generation from atum_private.company_channel_admissions where company=current_setting('s.company')::uuid
    and channel=current_setting('s.private')::uuid and member=current_setting('s.member')::uuid),
  'ordinary member roster carries the current admission generation');
update atum_private.company_workspaces set private_channel_membership_policy='admins'
  where principal=current_setting('s.company')::uuid;
select lives_ok(format('select atum.company_channel_read_v14(%L,%L,%L,%L)',current_setting('s.member'),
  'members',current_setting('s.company'),current_setting('s.private')),
  'admin-restricted membership keeps the admitted member roster readable');
select lives_ok(format('select atum.company_workspace_list_v18(%L,%L,%L,%L,null,null,null,20)',
  current_setting('s.member'),'channel_members',current_setting('s.company'),current_setting('s.private')),
  'admin-restricted membership keeps the paginated roster readable');
select is(pg_temp.err(format('select atum.company_channel_command_v15(%L,%L,%L,%L)',current_setting('s.member'),
  current_setting('s.company'),current_setting('s.private'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','add','memberRef',atum_private.company_member_ref(current_setting('s.company')::uuid,current_setting('s.other')::uuid),
    'expectedChannelGeneration',(select generation from atum_private.company_channels where id=current_setting('s.private')::uuid)))),
  'P0001/matrix_denied/','admin-restricted membership denies ordinary member direct-add despite readable generations');
update atum_private.company_workspaces set private_channel_membership_policy='members'
  where principal=current_setting('s.company')::uuid;
select lives_ok(format('select atum.company_channel_read_v14(%L,%L,%L,%L)',current_setting('s.owner'),
  'members',current_setting('s.company'),current_setting('s.private')),
  'the admitted channel owner may read the moderation roster');
select ok(not exists(select 1 from jsonb_array_elements(atum.company_channel_read_v14(current_setting('s.other')::uuid,
  'browse',current_setting('s.company')::uuid,null)->'channels') c where c->>'id'=current_setting('s.private')),
  'private channels are absent from public browse');

-- Decline, cancel, and expiry retain visible revoking work until the room
-- manager witnesses every exclusion and possible Matrix grant.
select set_config('s.other_ref',atum_private.company_member_ref(current_setting('s.company')::uuid,
  current_setting('s.other')::uuid),true);
select set_config('s.private_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.private')::uuid),true);
select set_config('s.withdraw_inv',(atum.company_channel_command_v14(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid,current_setting('s.private')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','invite','memberRef',current_setting('s.other_ref'),
    'expectedChannelGeneration',current_setting('s.private_gen')::bigint))#>>'{invitation,id}'),true);
select set_config('s.private_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.private')::uuid),true);
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.other'),
  current_setting('s.company'),current_setting('s.private'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','decline','invitationId',current_setting('s.withdraw_inv'),
    'expectedChannelGeneration',current_setting('s.private_gen')::bigint)),
  'declining a private invitation starts witnessed withdrawal');
select is((select state from atum_private.company_channel_admissions where company=current_setting('s.company')::uuid
  and channel=current_setting('s.private')::uuid and member=current_setting('s.other')::uuid),'revoking',
  'decline remains revoking before the witness');
select is((select e->>'source' from jsonb_array_elements(atum.company_channel_room_plan_v11(
  current_setting('s.controller')::uuid,repeat('c',64),current_setting('s.company')::uuid,
  current_setting('s.private')::uuid,1)->'possibleGrants') e where e->>'memberRef'=current_setting('s.other_ref')),
  'uncertain','terminal invitation remains an uncertain possible grant');
select is(pg_temp.err(format('select pg_temp.reconcile_channel(%L,%L,false)',current_setting('s.company'),
  current_setting('s.private'))),'PT409/witness_incomplete/','withdrawal cannot clear without the possible-grant witness');
select is((pg_temp.reconcile_channel(current_setting('s.company')::uuid,current_setting('s.private')::uuid)->>'state'),
  'complete','the exact ban and possible-grant witness completes decline');
select is((atum.company_channel_room_lifecycle_v11(current_setting('s.controller')::uuid,repeat('c',64),
  current_setting('s.company')::uuid,current_setting('s.private')::uuid,jsonb_build_object('operation','plan'))
  ->>'roomState'),'ready','a complete 1.1 acknowledgement flips the lifecycle plan to ready');
select ok(not exists(select 1 from atum_private.company_channel_admissions where company=current_setting('s.company')::uuid
  and channel=current_setting('s.private')::uuid and member=current_setting('s.other')::uuid),
  'witnessed decline reaches none while retaining the immutable invitation attempt');

select set_config('s.private_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.private')::uuid),true);
select set_config('s.withdraw_inv',(atum.company_channel_command_v14(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid,current_setting('s.private')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','invite','memberRef',current_setting('s.other_ref'),
    'expectedChannelGeneration',current_setting('s.private_gen')::bigint))#>>'{invitation,id}'),true);
select set_config('s.private_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.private')::uuid),true);
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.member'),
  current_setting('s.company'),current_setting('s.private'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','cancel','invitationId',current_setting('s.withdraw_inv'),
    'expectedChannelGeneration',current_setting('s.private_gen')::bigint))),
  'P0001/matrix_denied/','channel invitation cancellation is company-admin-only');
select is((select state from atum_private.company_channel_invitations where id=current_setting('s.withdraw_inv')::uuid),
  'pending','a refused non-admin cancellation changes no invitation state');
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.owner'),
  current_setting('s.company'),current_setting('s.private'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','cancel','invitationId',current_setting('s.withdraw_inv'),
    'expectedChannelGeneration',current_setting('s.private_gen')::bigint)),
  'an admitted moderator cancels the fresh private invitation');
select is((select state from atum_private.company_channel_admissions where company=current_setting('s.company')::uuid
  and channel=current_setting('s.private')::uuid and member=current_setting('s.other')::uuid),'revoking',
  'cancel remains revoking before the witness');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.company'),current_setting('s.private')),
  'cancel reaches none only through room reconciliation');

select set_config('s.private_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.private')::uuid),true);
select set_config('s.withdraw_inv',(atum.company_channel_command_v14(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid,current_setting('s.private')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','invite','memberRef',current_setting('s.other_ref'),
    'expectedChannelGeneration',current_setting('s.private_gen')::bigint))#>>'{invitation,id}'),true);
update atum_private.company_channel_invitations set created_at=clock_timestamp()-interval '2 days',
  expires_at=clock_timestamp()-interval '1 day' where id=current_setting('s.withdraw_inv')::uuid;
select lives_ok(format('select atum.company_channel_read_v14(%L,%L,%L,%L)',current_setting('s.owner'),
  'read',current_setting('s.company'),current_setting('s.private')),'read synchronously observes invitation expiry');
select is((select state from atum_private.company_channel_invitations where id=current_setting('s.withdraw_inv')::uuid),
  'expired','expired invitation attempt is immutable terminal state');
select is((select state from atum_private.company_channel_admissions where company=current_setting('s.company')::uuid
  and channel=current_setting('s.private')::uuid and member=current_setting('s.other')::uuid),'revoking',
  'expiry remains revoking before the witness');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.company'),current_setting('s.private')),
  'expiry reaches none only through room reconciliation');

select set_config('s.private_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.private')::uuid),true);
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.owner'),
  current_setting('s.company'),current_setting('s.private'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','update_metadata','expectedChannelGeneration',current_setting('s.private_gen')::bigint,'visibility','public'))),
  'PT409/channel_visibility_immutable/','visibility is immutable even when carried for compare');
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.owner'),
  current_setting('s.company'),current_setting('s.private'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','update_metadata','expectedChannelGeneration',current_setting('s.private_gen')::bigint,
    'visibility','private','purpose','Need to know')),'same visibility permits metadata update');

select set_config('s.public',(atum.company_channel_command_v14(current_setting('s.member')::uuid,
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'operation','create',
  'displayName','Public work','visibility','public'))#>>'{channelId}'),true);
update atum_private.company_channels set state='active' where id=current_setting('s.public')::uuid;
update atum_private.company_channel_rooms set create_attempted=true,room='!public:channel-v14.test',
  room_digest=repeat('2',64) where channel=current_setting('s.public')::uuid;
select is((select c->>'joined' from jsonb_array_elements(atum.company_channel_read_v14(
  current_setting('s.other')::uuid,'browse',current_setting('s.company')::uuid,null)->'channels') c
  where c->>'id'=current_setting('s.public')),'false','public metadata is browsable before admission');
select is(pg_temp.err(format('select atum.company_channel_read_v14(%L,%L,%L,%L)',current_setting('s.other'),
  'read',current_setting('s.company'),current_setting('s.public'))),
  'P0001/channel_not_admitted/','public content is denied before explicit join');
select set_config('s.public_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.public')::uuid),true);
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.other'),
  current_setting('s.company'),current_setting('s.public'),jsonb_build_object('requestId',gen_random_uuid(),
  'operation','join','expectedChannelGeneration',current_setting('s.public_gen')::bigint)),
  'active company member explicitly joins a public channel');
select set_config('s.public_removed_gen',(select generation::text from atum_private.company_channel_admissions
  where company=current_setting('s.company')::uuid and channel=current_setting('s.public')::uuid
    and member=current_setting('s.other')::uuid),true);
select set_config('s.public_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.public')::uuid),true);
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.member'),
  current_setting('s.company'),current_setting('s.public'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','remove','memberRef',current_setting('s.other_ref'),
    'expectedChannelGeneration',current_setting('s.public_gen')::bigint,
    'expectedAdmissionGeneration',current_setting('s.public_removed_gen')::bigint)),
  'public-channel creator starts removal');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.company'),current_setting('s.public')),
  'public-channel removal is witnessed');
select ok(not exists(select 1 from atum_private.company_channel_admissions where company=current_setting('s.company')::uuid
  and channel=current_setting('s.public')::uuid and member=current_setting('s.other')::uuid),
  'a witnessed public removal advances through none and prunes the terminal exclusion');
select set_config('s.public_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.public')::uuid),true);
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.other'),
  current_setting('s.company'),current_setting('s.public'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','join','expectedChannelGeneration',current_setting('s.public_gen')::bigint)),
  'removed public member may self-join again');
select is((select generation from atum_private.company_channel_admissions where company=current_setting('s.company')::uuid
  and channel=current_setting('s.public')::uuid and member=current_setting('s.other')::uuid),
  current_setting('s.public_removed_gen')::bigint+2,
  'public re-entry consumes a none generation before the fresh active admission');
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.other'),
  current_setting('s.company'),(select id from atum_private.company_channels where company=current_setting('s.company')::uuid
    and system_key='default'),jsonb_build_object('requestId',gen_random_uuid(),'operation','leave',
    'expectedChannelGeneration',1,'expectedAdmissionGeneration',1))),
  'PT409/default_channel_protected/','#general cannot be left');

select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.owner'),
  current_setting('s.company'),null,jsonb_build_object('requestId',gen_random_uuid(),'operation','create',
    'displayName','Public work','visibility','public'))),
  'PT409/channel_name_conflict/','public names are unique within the company');
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,null,%L)',current_setting('s.owner'),
  current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),'operation','create',
    'displayName','Secret','visibility','private')),'private names need not be unique');

select set_config('s.legacy',atum.company_channel_command_v11(current_setting('s.other')::uuid,'list',
  current_setting('s.company')::uuid,null,'{}')::text,true);
select ok(not (current_setting('s.legacy')::text ~ 'Secret') and current_setting('s.legacy')::text ~ '"visibility": "company"',
  'old wires see admitted public channels only in the closed company shape');
select is(pg_temp.err(format('select atum.company_channel_command_v11(%L,%L,%L,%L,%L)',current_setting('s.owner'),
  'archive',current_setting('s.company'),(select id from atum_private.company_channels
    where company=current_setting('s.company')::uuid and system_key='default'),jsonb_build_object('requestId',gen_random_uuid()))),
  'PT409/matrix_request_conflict/','legacy #general archive stays protected in a plain old conflict');
select set_config('s.legacy_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.public')::uuid),true);
select is(pg_temp.err(format('select atum.company_channel_command_v11(%L,%L,%L,%L,%L)',current_setting('s.other'),
  'join',current_setting('s.company'),current_setting('s.public'),jsonb_build_object('requestId',gen_random_uuid(),
    'expectedChannelGeneration',current_setting('s.legacy_gen')::bigint))),
  'P0001/matrix_invalid/','legacy wire refuses newer admission mutations without effect');
select is((select generation from atum_private.company_channels where id=current_setting('s.public')::uuid),
  current_setting('s.legacy_gen')::bigint,'refused legacy mutation changes no channel generation');
select set_config('s.legacy_channel',(atum.company_channel_command_v14(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'operation','create',
    'displayName','Legacy archive','visibility','public'))#>>'{channelId}'),true);
update atum_private.company_channels set state='active' where id=current_setting('s.legacy_channel')::uuid;
select set_config('s.legacy_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.legacy_channel')::uuid),true);
select set_config('s.legacy_archive_req',gen_random_uuid()::text,true);
select lives_ok(format('select atum.company_channel_command_v11(%L,%L,%L,%L,%L)',current_setting('s.owner'),
  'archive',current_setting('s.company'),current_setting('s.legacy_channel'),
  jsonb_build_object('requestId',current_setting('s.legacy_archive_req')::uuid)),
  'legacy archive applies under the channel lock');
select is((select generation from atum_private.company_channels where id=current_setting('s.legacy_channel')::uuid),
  current_setting('s.legacy_gen')::bigint+1,'legacy archive advances exactly the locked current generation');
-- A replay of a legacy request applies nothing. Its exact repeat is the stored channel, not a
-- generation conflict, and the same request id under another operation still conflicts.
select lives_ok(format('select atum.company_channel_command_v11(%L,%L,%L,%L,%L)',current_setting('s.owner'),
  'archive',current_setting('s.company'),current_setting('s.legacy_channel'),
  jsonb_build_object('requestId',current_setting('s.legacy_archive_req')::uuid)),
  'an exact legacy archive replay is idempotent');
select is((select generation from atum_private.company_channels where id=current_setting('s.legacy_channel')::uuid),
  current_setting('s.legacy_gen')::bigint+1,'the legacy archive replay applies nothing');
select is(pg_temp.err(format('select atum.company_channel_command_v11(%L,%L,%L,%L,%L)',current_setting('s.owner'),
  'restore',current_setting('s.company'),current_setting('s.legacy_channel'),
  jsonb_build_object('requestId',current_setting('s.legacy_archive_req')::uuid))),
  'PT409/matrix_request_conflict/','the same request id under another operation is still a conflict');

-- A legacy create admits the active roster once. Its replay returns the same channel and must not
-- run that admission again: a member who has since left is `revoking` until their ban is witnessed,
-- and re-running it would turn them back into `active` under a new generation.
select set_config('s.lc_req',gen_random_uuid()::text,true);
select set_config('s.lc',(atum.company_channel_command(current_setting('s.owner')::uuid,'create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',current_setting('s.lc_req')::uuid,
  'displayName','Legacy create replay'))#>>'{channel,id}'),true);
select is((select count(*)::integer from atum_private.company_channel_admissions
    where channel=current_setting('s.lc')::uuid and state='active'),
  (select count(*)::integer from atum_private.company_memberships
    where company=current_setting('s.company')::uuid and state='active'),
  'a legacy create admits the active roster at creation');
select set_config('s.lc_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.lc')::uuid),true);
select set_config('s.lc_admission',(select generation::text from atum_private.company_channel_admissions
  where channel=current_setting('s.lc')::uuid and member=current_setting('s.member')::uuid),true);
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.member'),
  current_setting('s.company'),current_setting('s.lc'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','leave','expectedChannelGeneration',current_setting('s.lc_gen')::bigint,
    'expectedAdmissionGeneration',current_setting('s.lc_admission')::bigint)),
  'a member leaves the legacy-created channel');
select is((select state from atum_private.company_channel_admissions
    where channel=current_setting('s.lc')::uuid and member=current_setting('s.member')::uuid),'revoking',
  'the departure waits for its ban witness');
select is(atum.company_channel_command(current_setting('s.owner')::uuid,'create',current_setting('s.company')::uuid,null,
  jsonb_build_object('requestId',current_setting('s.lc_req')::uuid,'displayName','Legacy create replay'))#>>'{channel,id}',
  current_setting('s.lc'),'an exact legacy create replay returns the same channel');
select is((select state||':'||generation from atum_private.company_channel_admissions
    where channel=current_setting('s.lc')::uuid and member=current_setting('s.member')::uuid),
  'revoking:'||current_setting('s.lc_admission'),
  'a legacy create replay does not turn a revoking admission back into an active one');

-- A malformed reconciliation cannot replace the two generation keys with junk,
-- and the mutation itself owns the live lease check.
select set_config('s.fence_plan',atum.company_channel_room_plan_v11(current_setting('s.controller')::uuid,repeat('c',64),
  current_setting('s.company')::uuid,current_setting('s.private')::uuid,1)::text,true);
select is(pg_temp.err(format('select atum.company_channel_room_reconciled_v11(%L,%L,%L,%L,%L)',
  current_setting('s.controller'),repeat('c',64),current_setting('s.company'),current_setting('s.private'),
  jsonb_build_object('schemaVersion',2,'companyId',current_setting('s.company')::uuid,
    'channelId',current_setting('s.private')::uuid,'junkPlan',1,'invitedMemberRefs','[]'::jsonb,
    'bannedMemberRefs','[]'::jsonb,'witnessedPossibleGrantUserIds','[]'::jsonb,'junkMetadata',1,
    'policyWitness',repeat('a',64),'fence',jsonb_build_object('assignmentEpoch',1,
      'holderId',current_setting('s.holder')::uuid,'leaseToken',current_setting('s.lease'))))),
  'PT409/stale_plan/','junk keys cannot skip the stale-plan fence');
select is(pg_temp.err(format('select atum.company_channel_room_reconciled_v11(%L,%L,%L,%L,%L)',
  current_setting('s.controller'),repeat('c',64),current_setting('s.company'),current_setting('s.private'),
  jsonb_build_object('schemaVersion',2,'companyId',current_setting('s.company')::uuid,
    'channelId',current_setting('s.private')::uuid,
    'planGeneration',(current_setting('s.fence_plan')::jsonb->>'planGeneration')::bigint,
    'invitedMemberRefs','[]'::jsonb,'bannedMemberRefs','[]'::jsonb,
    'witnessedPossibleGrantUserIds','[]'::jsonb,
    'metadataRevision',(current_setting('s.fence_plan')::jsonb#>>'{metadata,metadataRevision}')::bigint,
    'policyWitness',repeat('a',64),'fence',jsonb_build_object('assignmentEpoch',1,
      'holderId',current_setting('s.holder')::uuid,'leaseToken',repeat('z',64))))),
  'P0001/matrix_denied/','reconciliation checks the holder and lease in its own SQL transaction');

-- Removing an invited channel member closes the immutable pending attempt.
select set_config('s.later_company_inv',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','channel_later','role','member'))#>>'{invitation,id}'),true);
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting('s.later'),
  'invitation-accept',current_setting('s.company'),current_setting('s.later_company_inv'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept')),'later member joins the company');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('s.later'),
  current_setting('s.issuer'),'later','@later:channel-v14.test'),
  'later member has a Matrix identity but still never joined either ordinary channel');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.company'),current_setting('s.public')),
  'the public room reconciles only its admitted roster after the hire');
select lives_ok(format('select atum_private.company_drive_authority(%L,%L,%L,false)',current_setting('s.member'),
  current_setting('s.company'),current_setting('s.public')),
  'legacy v1 file authority follows channel admission rather than the whole company roster');
select set_config('s.later_ref',atum_private.company_member_ref(current_setting('s.company')::uuid,
  current_setting('s.later')::uuid),true);
select set_config('s.private_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.private')::uuid),true);
select set_config('s.later_channel_inv',(atum.company_channel_command_v14(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid,current_setting('s.private')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','invite','memberRef',current_setting('s.later_ref'),
    'expectedChannelGeneration',current_setting('s.private_gen')::bigint))#>>'{invitation,id}'),true);
select set_config('s.later_admission_gen',(select generation::text from atum_private.company_channel_admissions
  where company=current_setting('s.company')::uuid and channel=current_setting('s.private')::uuid
    and member=current_setting('s.later')::uuid),true);
select set_config('s.private_gen',(select generation::text from atum_private.company_channels
  where id=current_setting('s.private')::uuid),true);
select lives_ok(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',current_setting('s.owner'),
  current_setting('s.company'),current_setting('s.private'),jsonb_build_object('requestId',gen_random_uuid(),
    'operation','remove','memberRef',current_setting('s.later_ref'),
    'expectedChannelGeneration',current_setting('s.private_gen')::bigint,
    'expectedAdmissionGeneration',current_setting('s.later_admission_gen')::bigint)),
  'admin removal accepts an invited channel member');
select is((select state from atum_private.company_channel_invitations where id=current_setting('s.later_channel_inv')::uuid),
  'cancelled','removing an invited channel member cancels the pending invitation');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.company'),current_setting('s.private')),
  'the cancelled invitation is witnessed before company offboarding');

-- The member never joined either ordinary room. Exact reconciliation records a
-- durable negative witness for both instead of leaving company removal wedged.
update atum_private.company_channels set state='active' where company=current_setting('s.company')::uuid and system_key='default';
update atum_private.company_channel_rooms set create_attempted=true,room='!general:channel-v14.test',
  room_digest=repeat('9',64) where company=current_setting('s.company')::uuid
    and channel=(select id from atum_private.company_channels where company=current_setting('s.company')::uuid and system_key='default');
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'remove-member',
  current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberRef',current_setting('s.later_ref'))),
  'multi-channel company removal starts');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.company'),
  (select id from atum_private.company_channels where company=current_setting('s.company')::uuid and system_key='default')),
  '#general records the required ban witness');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.company'),current_setting('s.private')),
  'private room records that the leaver had nothing to ban');
select ok((select nothing_to_ban_at is not null from atum_private.company_member_removal_channels
  where company=current_setting('s.company')::uuid and member=current_setting('s.later')::uuid
    and channel=current_setting('s.private')::uuid),
  'the private-room negative witness is explicit in the removal ledger before completion');
select is((select state from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.later')::uuid),'revoking','the remaining public room still gates completion');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.company'),current_setting('s.public')),
  'public room records that the leaver had nothing to ban');
select is((select state from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.later')::uuid),'removed','multi-channel offboarding completes');
select set_config('s.later_reinvite',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','channel_later','role','member'))#>>'{invitation,id}'),true);
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting('s.later'),
  'invitation-accept',current_setting('s.company'),current_setting('s.later_reinvite'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept')),
  'a fully removed member can be invited and admitted again');

-- The predecessor v1 context retained every historical company-removal row and
-- failed at 101 exclusions before a negotiated 1.1 pass could prune anything.
-- The lifecycle-only v1 projection now reads admission authority instead.
do $history$
declare v_member uuid; v_subject text;
begin
  for i in 1..101 loop
    v_subject:='history'||i::text;
    v_member:=(atum.matrix_resolve_principal(current_setting('s.issuer'),v_subject)->>'principal')::uuid;
    perform atum.matrix_human_user_record(v_member,current_setting('s.issuer'),v_subject,
      '@history'||i::text||':channel-v14.test');
    insert into atum_private.company_memberships(company,member,role,state,invited_by,admission_epoch)
      values(current_setting('s.company')::uuid,v_member,'member','removed',current_setting('s.owner')::uuid,0);
    insert into atum_private.company_member_removal_channels(company,member,channel,effect_state,room,room_generation,banned_at)
      values(current_setting('s.company')::uuid,v_member,current_setting('s.private')::uuid,'bound',
        '!private:channel-v14.test',(select generation from atum_private.company_channels
          where id=current_setting('s.private')::uuid),clock_timestamp());
  end loop;
end $history$;
select lives_ok(format('select atum.company_channel_room_lifecycle_v11(%L,%L,%L,%L,%L)',
  current_setting('s.controller'),repeat('c',64),current_setting('s.company'),current_setting('s.private'),
  jsonb_build_object('operation','plan')),
  'the lifecycle v1 plan ignores more than 100 already-witnessed historical company exclusions');

-- Offboarding must not wedge on a ban that a later channel change made stale, and a
-- company removal must close the leaver's pending channel invitations. A separate
-- company keeps the 101-row history above out of these room plans.
create function pg_temp.c2_hire(p_handle text,p_subject text) returns void language plpgsql as $$
declare v_invitation uuid;
begin
  v_invitation:=(atum.company_admin_command(current_setting('s.c2_owner')::uuid,'invitation-create',
    current_setting('s.c2')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle',p_handle,'role','member'))#>>'{invitation,id}')::uuid;
  perform atum.company_admin_command(current_setting('s.'||p_subject)::uuid,'invitation-accept',
    current_setting('s.c2')::uuid,v_invitation,jsonb_build_object('requestId',gen_random_uuid(),'action','accept'));
end $$;
create function pg_temp.c2_channel(p_actor text,p_channel uuid,p_input jsonb) returns jsonb language plpgsql as $$
begin
  return atum.company_channel_command_v14(current_setting('s.'||p_actor)::uuid,current_setting('s.c2')::uuid,p_channel,
    jsonb_build_object('requestId',gen_random_uuid())
      ||case when p_channel is null then '{}'::jsonb else jsonb_build_object('expectedChannelGeneration',
        (select generation from atum_private.company_channels where id=p_channel)) end||p_input);
end $$;
create function pg_temp.c2_remove(p_subject text) returns jsonb language plpgsql as $$
begin
  return atum.company_workspace_command_v11(current_setting('s.c2_owner')::uuid,'remove-member',
    current_setting('s.c2')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'memberRef',
      atum_private.company_member_ref(current_setting('s.c2')::uuid,current_setting('s.'||p_subject)::uuid)));
end $$;
create function pg_temp.c2_state(p_subject text) returns text language sql as $$
  select state from atum_private.company_memberships where company=current_setting('s.c2')::uuid
    and member=current_setting('s.'||p_subject)::uuid $$;
create function pg_temp.c2_ledger(p_subject text,p_channel text) returns atum_private.company_member_removal_channels
language sql as $$
  select x from atum_private.company_member_removal_channels x where x.company=current_setting('s.c2')::uuid
    and x.member=current_setting('s.'||p_subject)::uuid and x.channel=current_setting('s.'||p_channel)::uuid $$;

select set_config('s.c2_owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'c2owner')->>'principal',true);
select set_config('s.c2_a',atum.matrix_resolve_principal(current_setting('s.issuer'),'c2a')->>'principal',true);
select set_config('s.c2_b',atum.matrix_resolve_principal(current_setting('s.issuer'),'c2b')->>'principal',true);
select set_config('s.c2_c',atum.matrix_resolve_principal(current_setting('s.issuer'),'c2c')->>'principal',true);
select set_config('s.c2_j',atum.matrix_resolve_principal(current_setting('s.issuer'),'c2j')->>'principal',true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('stale_ban_a','assigned',current_setting('s.c2_a')::uuid,1,1),
  ('stale_ban_b','assigned',current_setting('s.c2_b')::uuid,1,1),
  ('stale_ban_c','assigned',current_setting('s.c2_c')::uuid,1,1),
  ('stale_ban_j','assigned',current_setting('s.c2_j')::uuid,1,1);
insert into atum_private.company_creation_allowlist(principal,note)
  values(current_setting('s.c2_owner')::uuid,'0278 stale ban');
select set_config('s.c2',(atum.company_workspace_command_v11(current_setting('s.c2_owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Stale ban'))#>>'{company,id}'),true);
do $stale_fixture$
declare v_company uuid:=current_setting('s.c2')::uuid; v_general uuid; v_p2 uuid; v_q uuid;
begin
  perform atum.matrix_human_user_record(current_setting('s.c2_owner')::uuid,current_setting('s.issuer'),
    'c2owner','@c2owner:channel-v14.test');
  perform pg_temp.c2_hire('stale_ban_a','c2_a'); perform pg_temp.c2_hire('stale_ban_b','c2_b');
  perform pg_temp.c2_hire('stale_ban_c','c2_c'); perform pg_temp.c2_hire('stale_ban_j','c2_j');
  perform atum.matrix_human_user_record(current_setting('s.c2_a')::uuid,current_setting('s.issuer'),'c2a','@c2a:channel-v14.test');
  perform atum.matrix_human_user_record(current_setting('s.c2_b')::uuid,current_setting('s.issuer'),'c2b','@c2b:channel-v14.test');
  perform atum.matrix_human_user_record(current_setting('s.c2_c')::uuid,current_setting('s.issuer'),'c2c','@c2c:channel-v14.test');
  perform atum.matrix_human_user_record(current_setting('s.c2_j')::uuid,current_setting('s.issuer'),'c2j','@c2j:channel-v14.test');
  select id into v_general from atum_private.company_channels where company=v_company and system_key='default';
  v_p2:=(pg_temp.c2_channel('c2_owner',null,jsonb_build_object('operation','create',
    'displayName','Stale ban public','visibility','public'))->>'channelId')::uuid;
  v_q:=(pg_temp.c2_channel('c2_owner',null,jsonb_build_object('operation','create',
    'displayName','Stale ban private','visibility','private'))->>'channelId')::uuid;
  update atum_private.company_channels set state='active' where id in (v_general,v_p2,v_q);
  update atum_private.company_channel_rooms set create_attempted=true,room='!c2-'||channel::text||':channel-v14.test',
    room_digest=repeat('5',64) where channel in (v_general,v_p2,v_q);
  perform pg_temp.c2_channel('c2_a',v_p2,jsonb_build_object('operation','join'));
  perform pg_temp.c2_channel('c2_b',v_p2,jsonb_build_object('operation','join'));
  perform set_config('s.c2_general',v_general::text,true);
  perform set_config('s.c2_p2',v_p2::text,true);
  perform set_config('s.c2_q',v_q::text,true);
  perform pg_temp.reconcile_channel(v_company,v_general);
  perform pg_temp.reconcile_channel(v_company,v_p2);
  perform pg_temp.reconcile_channel(v_company,v_q);
end $stale_fixture$;

-- (a) Another member joins the room after the leaver's ban. The channel generation
-- moved on, so the ban no longer counts and the admission that would re-ban is pruned.
select lives_ok(format('select pg_temp.c2_remove(%L)','c2_a'),'stale ban (join): removal of a member in two rooms starts');
select is(pg_temp.c2_state('c2_a'),'revoking','stale ban (join): both rooms hold the leaver, so removal waits for the witness');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.c2'),current_setting('s.c2_q')),
  'stale ban (join): the private room records that the leaver had nothing to ban');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.c2'),current_setting('s.c2_p2')),
  'stale ban (join): the first room bans the leaver');
select ok((pg_temp.c2_ledger('c2_a','c2_p2')).banned_at is not null,
  'stale ban (join): the ban is recorded in the removal ledger');
select is(pg_temp.c2_state('c2_a'),'revoking','stale ban (join): the other room still gates completion');
select lives_ok(format('select pg_temp.c2_channel(%L,%L,%L)','c2_j',current_setting('s.c2_p2'),
  jsonb_build_object('operation','join')),'stale ban (join): another member joins the banned-in room afterwards');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.c2'),current_setting('s.c2_p2')),
  'stale ban (join): the changed room reconciles at its new generation');
select ok((pg_temp.c2_ledger('c2_a','c2_p2')).nothing_to_ban_at is not null
  and (pg_temp.c2_ledger('c2_a','c2_p2')).banned_at is null,
  'stale ban (join): a ban made stale by a later channel generation is re-witnessed as absence');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.c2'),current_setting('s.c2_general')),
  'stale ban (join): the last room bans the leaver');
select is(pg_temp.c2_state('c2_a'),'removed','stale ban (join): the removal completes instead of wedging revoking');
select lives_ok(format('select pg_temp.c2_hire(%L,%L)','stale_ban_a','c2_a'),
  'stale ban (join): the removed member can be invited and admitted again');

-- (b) #general's topic is edited after the leaver's ban there.
select lives_ok(format('select pg_temp.c2_remove(%L)','c2_b'),'stale ban (topic): removal of a member in two rooms starts');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.c2'),current_setting('s.c2_q')),
  'stale ban (topic): the private room records that the leaver had nothing to ban');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.c2'),current_setting('s.c2_general')),
  'stale ban (topic): #general bans the leaver');
select ok((pg_temp.c2_ledger('c2_b','c2_general')).banned_at is not null,
  'stale ban (topic): the #general ban is recorded in the removal ledger');
select is(pg_temp.c2_state('c2_b'),'revoking','stale ban (topic): the other room still gates completion');
select lives_ok(format('select pg_temp.c2_channel(%L,%L,%L)','c2_owner',current_setting('s.c2_general'),
  jsonb_build_object('operation','update_metadata','topic','Edited after the ban')),
  'stale ban (topic): #general''s topic is edited afterwards');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.c2'),current_setting('s.c2_general')),
  'stale ban (topic): #general reconciles at its new generation');
select ok((pg_temp.c2_ledger('c2_b','c2_general')).nothing_to_ban_at is not null
  and (pg_temp.c2_ledger('c2_b','c2_general')).banned_at is null,
  'stale ban (topic): the #general ban made stale by the edit is re-witnessed as absence');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.c2'),current_setting('s.c2_p2')),
  'stale ban (topic): the last room bans the leaver');
select is(pg_temp.c2_state('c2_b'),'removed','stale ban (topic): the removal completes instead of wedging revoking');
select lives_ok(format('select pg_temp.c2_hire(%L,%L)','stale_ban_b','c2_b'),
  'stale ban (topic): the removed member can be invited and admitted again');

-- A pending private-channel invitation belongs to the membership it was issued to. If it
-- survived company removal, a re-admitted member's fresh invitation would collide with it.
select lives_ok(format('select pg_temp.c2_channel(%L,%L,%L)','c2_owner',current_setting('s.c2_q'),
  jsonb_build_object('operation','invite','memberRef',atum_private.company_member_ref(current_setting('s.c2')::uuid,
    current_setting('s.c2_c')::uuid))),'invitation cleanup: a private invitation is issued to the future leaver');
select lives_ok(format('select pg_temp.c2_channel(%L,%L,%L)','c2_owner',current_setting('s.c2_q'),
  jsonb_build_object('operation','invite','memberRef',atum_private.company_member_ref(current_setting('s.c2')::uuid,
    current_setting('s.c2_j')::uuid))),'invitation cleanup: another member holds a pending invitation to the same room');
select lives_ok(format('select pg_temp.c2_remove(%L)','c2_c'),'invitation cleanup: company removal of the invited member starts');
select is(pg_temp.c2_state('c2_c'),'revoking','invitation cleanup: the leaver waits for the ban witness');
select is((select state from atum_private.company_channel_invitations where company=current_setting('s.c2')::uuid
  and channel=current_setting('s.c2_q')::uuid and member=current_setting('s.c2_c')::uuid),'cancelled',
  'invitation cleanup: company removal cancels the leaver''s pending channel invitation');
select is((select state from atum_private.company_channel_invitations where company=current_setting('s.c2')::uuid
  and channel=current_setting('s.c2_q')::uuid and member=current_setting('s.c2_j')::uuid),'pending',
  'invitation cleanup: it cancels only the removed member''s invitations');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.c2'),current_setting('s.c2_general')),
  'invitation cleanup: #general bans the leaver');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.c2'),current_setting('s.c2_q')),
  'invitation cleanup: the private room bans the cancelled invitee');
select lives_ok(format('select pg_temp.reconcile_channel(%L,%L)',current_setting('s.c2'),current_setting('s.c2_p2')),
  'invitation cleanup: the public room records that the leaver had nothing to ban');
select is(pg_temp.c2_state('c2_c'),'removed','invitation cleanup: the removal completes');
select lives_ok(format('select pg_temp.c2_hire(%L,%L)','stale_ban_c','c2_c'),
  'invitation cleanup: the removed member is invited and admitted again');
select lives_ok(format('select pg_temp.c2_channel(%L,%L,%L)','c2_owner',current_setting('s.c2_q'),
  jsonb_build_object('operation','invite','memberRef',atum_private.company_member_ref(current_setting('s.c2')::uuid,
    current_setting('s.c2_c')::uuid))),
  'invitation cleanup: a re-admitted member can be invited to the private channel again');

select * from finish();
rollback;
