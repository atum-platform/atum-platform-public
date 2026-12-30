begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok((select relrowsecurity from pg_class where oid=('atum_private.'||t)::regclass)
  and not has_table_privilege('anon','atum_private.'||t,'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated','atum_private.'||t,'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role','atum_private.'||t,'SELECT,INSERT,UPDATE,DELETE'),
  t||' is private to the authority') from unnest(array['company_workspaces','company_memberships',
    'company_projects','company_project_members','company_requests']) t;
select ok(has_function_privilege('service_role',f,'EXECUTE')
  and not has_function_privilege('anon',f,'EXECUTE') and not has_function_privilege('authenticated',f,'EXECUTE')
  and not has_function_privilege('public',f,'EXECUTE'),f||' is service-only') from unnest(array[
  'atum.company_workspace_command(uuid,text,uuid,jsonb)',
  'atum.company_project_authority(uuid,uuid,uuid,bigint)']) f;
select ok(not has_function_privilege('service_role',f,'EXECUTE'),f||' is not an independent runtime capability')
  from unnest(array['atum_private.company_actor(uuid)','atum_private.company_role(uuid,uuid)',
    'atum_private.company_summary(uuid,uuid)','atum_private.company_snapshot(uuid,uuid)']) f;

select set_config('c1.actor',atum.matrix_resolve_principal('https://company-tap.invalid/',gen_random_uuid()::text)->>'principal',true);
select set_config('c1.other',atum.matrix_resolve_principal('https://company-tap.invalid/',gen_random_uuid()::text)->>'principal',true);
select set_config('c1.request',gen_random_uuid()::text,true);
select is(atum.company_workspace_command(current_setting('c1.actor')::uuid,'list',null,'{}'),
  '{"schemaVersion":1,"companies":[],"invitations":[]}'::jsonb,'a genuinely new account has no companies');
select set_config('c1.created',atum.company_workspace_command(current_setting('c1.actor')::uuid,'create',null,
  jsonb_build_object('requestId',current_setting('c1.request'),'displayName','Company TAP'))::text,true);
select set_config('c1.company',current_setting('c1.created')::jsonb#>>'{company,id}',true);
select is((select kind from atum.principals where id=current_setting('c1.company')::uuid),'organization',
  'company identity reuses an organization principal');
select is(atum.company_workspace_command(current_setting('c1.actor')::uuid,'create',null,
  jsonb_build_object('requestId',current_setting('c1.request'),'displayName','Company TAP')),
  current_setting('c1.created')::jsonb,'identical creation replay makes no second organization');
select throws_ok(format('select atum.company_workspace_command(%L,%L,null,%L)',current_setting('c1.actor'),'create',
  jsonb_build_object('requestId',current_setting('c1.request'),'displayName','Changed')::text),'PT409','matrix_request_conflict',
  'changed replay is a conflict');
select throws_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('c1.other'),'read',
  current_setting('c1.company'),'{}'),'matrix_denied','another person cannot read the company');
select set_config('c1.invited',atum.company_workspace_command(current_setting('c1.actor')::uuid,'invite',current_setting('c1.company')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'memberPrincipal',current_setting('c1.other'),'role','member'))::text,true);
select throws_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('c1.other'),'read',
  current_setting('c1.company'),'{}'),'matrix_denied','invitation alone grants no read');
select set_config('c1.invitation',atum.company_workspace_command(current_setting('c1.other')::uuid,'list',null,'{}')#>>'{invitations,0,id}',true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('c1.other'),'accept',
  current_setting('c1.company'),jsonb_build_object('requestId',gen_random_uuid(),'invitationId',current_setting('c1.invitation'))::text),
  'only the invited person accepts membership');
select set_config('c1.project_view',atum.company_workspace_command(current_setting('c1.actor')::uuid,'create-project',current_setting('c1.company')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Project TAP'))::text,true);
select set_config('c1.project',current_setting('c1.project_view')::jsonb#>>'{projects,0,id}',true);
select is(atum.company_workspace_command(current_setting('c1.other')::uuid,'read',current_setting('c1.company')::uuid,'{}')->'projects',
  '[]'::jsonb,'company membership does not grant project access');
select set_config('c1.with_member',atum.company_workspace_command(current_setting('c1.actor')::uuid,'project-member',current_setting('c1.company')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'projectId',current_setting('c1.project'),'memberPrincipal',current_setting('c1.other'),'included',true))::text,true);
select throws_ok(format('select atum.company_project_authority(%L,%L,%L,%L)',current_setting('c1.other'),current_setting('c1.company'),
  current_setting('c1.project'),current_setting('c1.project_view')::jsonb#>>'{company,authorityGeneration}'),
  'matrix_denied','stale audience generation is refused');
select lives_ok(format('select atum.company_project_authority(%L,%L,%L,%L)',current_setting('c1.other'),current_setting('c1.company'),
  current_setting('c1.project'),current_setting('c1.with_member')::jsonb#>>'{company,authorityGeneration}'),
  'current project audience is authorized');
select is(atum.company_workspace_command(current_setting('c1.actor')::uuid,'remove-member',current_setting('c1.company')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'memberPrincipal',current_setting('c1.other')))->>'state','revoking',
  'removal never claims Matrix cleanup complete');
select throws_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('c1.other'),'read',
  current_setting('c1.company'),'{}'),'matrix_denied','removed member loses domain access immediately');
-- 0277: the creator is the company's one owner, and the owner is protected by ownership transfer
-- (company-workspace/1.3: `owner_transfer_required` on every wire, legacy routes included) rather
-- than by the last-admin rule. A `revoking` member still counts as a member (0248), so the owner
-- cannot be removed while the removed person's Matrix cleanup is pending.
select throws_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('c1.actor'),'remove-member',
  current_setting('c1.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberPrincipal',current_setting('c1.actor'))::text),
  'PT409','owner_transfer_required','the owner cannot be removed while another member remains');
select throws_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('c1.actor'),'invite',
  current_setting('c1.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberPrincipal',current_setting('c1.other'),'role','member')::text),
  'PT409','matrix_request_conflict','pending Matrix revocation cannot be bypassed with a new invitation');
update atum.principals set state='suspended' where id=current_setting('c1.other')::uuid;
select throws_ok(format('select atum.company_workspace_command(%L,%L,null,%L)',current_setting('c1.other'),'list','{}'),
  'matrix_denied','suspended actor with no active membership cannot get an empty list');
select * from finish();
rollback;
