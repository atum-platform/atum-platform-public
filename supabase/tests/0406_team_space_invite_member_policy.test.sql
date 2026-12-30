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

select is((select company_invitation_policy from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),'members','default allows member invitations');
select lives_ok(format('select atum.company_email_invitation_authorize(%L,%L)',current_setting('s.member'),current_setting('s.company')),'member email preflight permitted');
select set_config('s.private',(atum.company_channel_command_v15(current_setting('s.member')::uuid,current_setting('s.company')::uuid,null,
 jsonb_build_object('requestId',gen_random_uuid(),'operation','create','displayName','Private','visibility','private',
 'initialMemberRefs',jsonb_build_array(atum_private.company_member_ref(current_setting('s.company')::uuid,current_setting('s.other')::uuid))))->>'channelId'),true);
select lives_ok(format('select atum.company_channel_read_v14(%L,%L,%L,%L)',current_setting('s.other'),'members',current_setting('s.company'),current_setting('s.private')),'ordinary admitted member reads roster');
select lives_ok(format('select atum.company_channel_read_v14(%L,%L,%L,%L)',current_setting('s.member'),'members',current_setting('s.company'),current_setting('s.private')),'creator reads roster');
select alike(pg_temp.err(format('select atum.company_channel_read_v14(%L,%L,%L,%L)',current_setting('s.owner'),'members',current_setting('s.company'),current_setting('s.private'))),'P0001/channel_unavailable/%','non-admitted owner cannot read private roster');
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,null,%L)',current_setting('s.member'),'invitation-create',current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','channel_later','role','member')),'member invites via legacy handle path');
select alike(pg_temp.err(format('select atum.company_admin_command(%L,%L,%L,null,%L)',current_setting('s.member'),'invitation-create',current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','channel_later','role','admin'))),'P0001/matrix_denied/%','member cannot invite admin');

select set_config('s.link_req',gen_random_uuid()::text,true);
select lives_ok(format('select atum.company_invite_link_command(%L,%L,%L,%L,%L,%L,%L)',current_setting('s.member'),'create',current_setting('s.company'),gen_random_uuid(),current_setting('s.link_req'),jsonb_build_object('requestId',current_setting('s.link_req'),'role','member'),repeat('b',64)),'member creates share link');
select lives_ok(format('select atum.company_workspace_list_v18(%L,%L,%L,%L,null,null,null,20)',current_setting('s.other'),'channel_members',current_setting('s.company'),current_setting('s.private')),'ordinary admitted member reads paginated roster');
select alike(pg_temp.err(format('select atum.company_workspace_list_v18(%L,%L,%L,%L,null,null,null,20)',current_setting('s.owner'),'channel_members',current_setting('s.company'),current_setting('s.private'))),'P0001/channel_unavailable/%','paginated roster denies non-admitted owner');
select set_config('s.matrix_target',atum.matrix_resolve_principal(current_setting('s.issuer'),'matrixtarget')->>'principal',true);
select atum.matrix_human_user_record(current_setting('s.matrix_target')::uuid,current_setting('s.issuer'),'matrixtarget','@matrix-target:channel-v14.test');
select lives_ok(format('select atum_private.company_invitation_create_matrix_user(%L,%L,%L)',current_setting('s.member'),current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser','@matrix-target:channel-v14.test','role','member')),'member invites handleless directory person');
select alike(pg_temp.err(format('select atum_private.company_invitation_create_matrix_user(%L,%L,%L)',current_setting('s.member'),current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser','@matrix-target:channel-v14.test','role','admin'))),'P0001/matrix_denied/%','directory member cannot invite as admin');
select lives_ok(format('select atum.company_email_invitation_create(%L,%L,%L,%L,1,null,%L,%L,%L,%L,%L)',current_setting('s.member'),current_setting('s.company'),gen_random_uuid(),decode(repeat('a',64),'hex'),gen_random_uuid(),repeat('c',64),decode(repeat('a',60),'hex'),decode(repeat('b',60),'hex'),'en'),'member queues unknown-email invitation');
select set_config('s.policy_req',gen_random_uuid()::text,true);
select lives_ok(format('select atum.company_admin_command_policy_v12(%L,%L,%L,null,%L)',current_setting('s.owner'),'policy-update',current_setting('s.company'),jsonb_build_object('requestId',current_setting('s.policy_req'),'expectedAuthorityGeneration',(select generation from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),'policy',jsonb_build_object('channelCreation','members','publicChannelMembership','members','privateChannelMembership','members','companyInvitations','admins'))),'owner restricts invites');
select is(atum.company_admin_command_policy_v12(current_setting('s.member')::uuid,'read',current_setting('s.company')::uuid,null,'{}')#>>'{company,policy,companyInvitations}','admins','member reads policy');
select alike(pg_temp.err(format('select atum.company_email_invitation_authorize(%L,%L)',current_setting('s.member'),current_setting('s.company'))),'P0001/matrix_denied/%','restricted member cannot email invite');
update atum_private.company_memberships set role='admin' where company=current_setting('s.company')::uuid and member=current_setting('s.member')::uuid;
select lives_ok(format('select atum.company_email_invitation_authorize(%L,%L)',current_setting('s.member'),current_setting('s.company')),'admin can invite under restriction');
select alike(pg_temp.err(format('select atum.company_admin_command(%L,%L,%L,null,%L)',current_setting('s.member'),'invitation-create',current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','channel_later','role','admin'))),'P0001/matrix_denied/%','admin cannot invite admin');
update atum_private.company_memberships set role='member' where company=current_setting('s.company')::uuid and member=current_setting('s.member')::uuid;
select alike(pg_temp.err(format('select atum.company_email_invitation_authorize(%L,%L)',current_setting('s.member'),current_setting('s.company'))),'P0001/matrix_denied/%','demoted admin loses restricted invitation authority');
select lives_ok(format('select atum.company_channel_read_v14(%L,%L,%L,%L)',current_setting('s.member'),'members',current_setting('s.company'),current_setting('s.private')),'demoted admitted creator retains roster read');
select alike(pg_temp.err(format('select atum_private.company_invitation_create_matrix_user(%L,%L,%L)',current_setting('s.member'),current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser','@matrix-target:channel-v14.test','role','member'))),'P0001/matrix_denied/%','demoted admin loses directory invite authority');
select set_config('s.link_req',gen_random_uuid()::text,true);
select alike(pg_temp.err(format('select atum.company_invite_link_command(%L,%L,%L,%L,%L,%L,%L)',current_setting('s.member'),'create',current_setting('s.company'),gen_random_uuid(),current_setting('s.link_req'),jsonb_build_object('requestId',current_setting('s.link_req'),'role','member'),repeat('d',64))),'P0001/matrix_denied/%','demoted admin loses share link creation');
select lives_ok(format('select atum.company_admin_command_policy_v11(%L,%L,%L,null,%L)',current_setting('s.owner'),'policy-update',current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),'expectedAuthorityGeneration',(select generation from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),'policy',jsonb_build_object('channelCreation','members','publicChannelMembership','members','privateChannelMembership','members'))),'old profile can update its policy fields');
select is((select company_invitation_policy from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),'admins','old policy update preserves invite restriction');
select * from finish();
rollback;
