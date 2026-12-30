begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok(to_regclass('atum_private.company_member_removal_channels') is not null,
  'removal reconciliation records exist');
select ok((select relrowsecurity from pg_class
  where oid='atum_private.company_member_removal_channels'::regclass)
  and not has_table_privilege('anon','atum_private.company_member_removal_channels','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated','atum_private.company_member_removal_channels','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role','atum_private.company_member_removal_channels','SELECT,INSERT,UPDATE,DELETE'),
  'removal reconciliation records are private under RLS');
select ok(has_function_privilege('service_role','atum.company_workspace_command(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.company_workspace_command(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('service_role','atum.company_workspace_command_v1(uuid,text,uuid,jsonb)','EXECUTE'),
  'only the wrapped workspace command is callable');

select set_config('tr.issuer','https://team-removal-tap.invalid/'||gen_random_uuid(),true);
select set_config('tr.owner',atum.matrix_resolve_principal(current_setting('tr.issuer'),md5(gen_random_uuid()::text))->>'principal',true);
select set_config('tr.member',atum.matrix_resolve_principal(current_setting('tr.issuer'),md5(gen_random_uuid()::text))->>'principal',true);
select set_config('tr.outsider',atum.matrix_resolve_principal(current_setting('tr.issuer'),md5(gen_random_uuid()::text))->>'principal',true);
select set_config('tr.company',(atum.company_workspace_command(current_setting('tr.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Removal TAP'))#>>'{company,id}'),true);
select set_config('tr.project',(atum.company_workspace_command(current_setting('tr.owner')::uuid,'create-project',current_setting('tr.company')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Sensitive project'))#>>'{projects,0,id}'),true);
select set_config('tr.channel_one',(atum.company_channel_command(current_setting('tr.owner')::uuid,'create',current_setting('tr.company')::uuid,null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','T1 one'))#>>'{channel,id}'),true);
select set_config('tr.channel_two',(atum.company_channel_command(current_setting('tr.owner')::uuid,'create',current_setting('tr.company')::uuid,null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','T1 two'))#>>'{channel,id}'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tr.owner'),'invite',current_setting('tr.company'),
  jsonb_build_object('requestId',gen_random_uuid(),'memberPrincipal',current_setting('tr.member'),'role','member')::text),
  'admin invites the member before removal');
select set_config('tr.invitation',atum.company_workspace_command(current_setting('tr.member')::uuid,'list',null,'{}')#>>'{invitations,0,id}',true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tr.member'),'accept',current_setting('tr.company'),
  jsonb_build_object('requestId',gen_random_uuid(),'invitationId',current_setting('tr.invitation'))::text),
  'member accepts the company invitation');
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tr.owner'),'project-member',current_setting('tr.company'),
  jsonb_build_object('requestId',gen_random_uuid(),'projectId',current_setting('tr.project'),'memberPrincipal',current_setting('tr.member'),'included',true)::text),
  'member receives the sensitive project grant');
select is((select count(*)::text from atum_private.company_project_members
  where company=current_setting('tr.company')::uuid and project=current_setting('tr.project')::uuid and member=current_setting('tr.member')::uuid),
  '1','fixture has one removable project grant');

select set_config('tr.remove_request',gen_random_uuid()::text,true);
select set_config('tr.removal',atum.company_workspace_command(current_setting('tr.owner')::uuid,'remove-member',current_setting('tr.company')::uuid,
  jsonb_build_object('requestId',current_setting('tr.remove_request')::uuid,'memberPrincipal',current_setting('tr.member')::uuid))::text,true);
select is(current_setting('tr.removal')::jsonb->>'state','revoking','removal stays loss-aware until the Matrix witness exists');
select is((select count(*)::text from atum_private.company_project_members
  where company=current_setting('tr.company')::uuid and member=current_setting('tr.member')::uuid),
  '0','removal clears all project grants in the command transaction');
select ok(not exists(select 1 from atum_private.company_channels c
  where c.company=current_setting('tr.company')::uuid and not exists(select 1
    from atum_private.company_member_removal_channels r
    where r.company=c.company and r.channel=c.id and r.member=current_setting('tr.member')::uuid)),
  'removal records every current company channel for reconciliation, including both platform defaults');
select ok(not exists(select 1 from atum_private.company_member_removal_channels
  where company=current_setting('tr.company')::uuid and member=current_setting('tr.member')::uuid
    and (room is not null or room_generation is not null or banned_at is not null)),
  '0196 records pending channel bans without fabricating Matrix completion');
select is(atum.company_workspace_command(current_setting('tr.owner')::uuid,'remove-member',current_setting('tr.company')::uuid,
  jsonb_build_object('requestId',current_setting('tr.remove_request')::uuid,'memberPrincipal',current_setting('tr.member')::uuid)),
  current_setting('tr.removal')::jsonb,'exact removal replay is side-effect free');
select throws_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tr.owner'),'remove-member',current_setting('tr.company'),
  jsonb_build_object('requestId',current_setting('tr.remove_request')::uuid,'memberPrincipal',current_setting('tr.outsider'))::text),
  'PT409','matrix_request_conflict','changed removal replay is refused');
select throws_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tr.member'),'read',current_setting('tr.company'),'{}'),
  'P0001','matrix_denied','revoking member loses company-domain access immediately');
select throws_ok(format('select atum.company_channel_command(%L,%L,%L,null,%L)',current_setting('tr.member'),'list',current_setting('tr.company'),'{}'),
  'P0001','matrix_denied','revoking member loses channel-directory access immediately');
select throws_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tr.outsider'),'read',current_setting('tr.company'),'{}'),
  'P0001','matrix_denied','outsider still cannot inspect the company during removal');

-- 0197 changes revoking to removed after a controller witnesses every ban.  The
-- 0196 invitation branch must be correct when that eventual state arrives.
update atum_private.company_memberships set state='removed'
  where company=current_setting('tr.company')::uuid and member=current_setting('tr.member')::uuid;
select throws_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tr.member'),'read',current_setting('tr.company'),'{}'),
  'P0001','matrix_denied','removed member remains denied before a fresh invitation');
select set_config('tr.reinvite_request',gen_random_uuid()::text,true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tr.owner'),'invite',current_setting('tr.company'),
  jsonb_build_object('requestId',current_setting('tr.reinvite_request')::uuid,'memberPrincipal',current_setting('tr.member'),'role','member')::text),
  'a removed member can receive a fresh invitation');
select is((select state from atum_private.company_memberships where company=current_setting('tr.company')::uuid and member=current_setting('tr.member')::uuid),
  'invited','fresh invitation restores only invitation state');
select is((select count(*)::text from atum_private.company_member_removal_channels
  where company=current_setting('tr.company')::uuid and member=current_setting('tr.member')::uuid),
  '0','fresh invitation clears stale pending-ban records');
select is((select count(*)::text from atum_private.company_project_members
  where company=current_setting('tr.company')::uuid and member=current_setting('tr.member')::uuid),
  '0','fresh invitation never restores prior project grants');
select throws_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tr.owner'),'invite',current_setting('tr.company'),
  jsonb_build_object('requestId',current_setting('tr.reinvite_request')::uuid,'memberPrincipal',current_setting('tr.member'),'role','admin')::text),
  'PT409','matrix_request_conflict','changed re-invitation replay is refused');
select set_config('tr.reinvitation',atum.company_workspace_command(current_setting('tr.member')::uuid,'list',null,'{}')#>>'{invitations,0,id}',true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tr.member'),'accept',current_setting('tr.company'),
  jsonb_build_object('requestId',gen_random_uuid(),'invitationId',current_setting('tr.reinvitation'))::text),
  'newly invited member accepts normally');
select throws_ok(format('select atum.company_project_authority(%L,%L,%L,%L)',current_setting('tr.member'),current_setting('tr.company'),
  current_setting('tr.project'),(select generation from atum_private.company_workspaces where principal=current_setting('tr.company')::uuid)),
  'P0001','matrix_denied','accepting a fresh invitation does not restore project authority');

-- A removed member is still subject to the ordinary company membership cap.
select set_config('tr.limit_company',(atum.company_workspace_command(current_setting('tr.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Removal limit TAP'))#>>'{company,id}'),true);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at)
select current_setting('tr.limit_company')::uuid,
  (atum.matrix_resolve_principal(current_setting('tr.issuer'),'limit-'||n)->>'principal')::uuid,
  'member','active',current_setting('tr.owner')::uuid,clock_timestamp()
from generate_series(1,99) n;
insert into atum_private.company_memberships(company,member,role,state,invited_by)
values(current_setting('tr.limit_company')::uuid,current_setting('tr.outsider')::uuid,'member','removed',current_setting('tr.owner')::uuid);
select throws_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('tr.owner'),'invite',current_setting('tr.limit_company'),
  jsonb_build_object('requestId',gen_random_uuid(),'memberPrincipal',current_setting('tr.outsider'),'role','member')::text),
  'PT429','matrix_company_limit','removed-member re-invitation respects the active-company membership limit');

select * from finish();
rollback;
