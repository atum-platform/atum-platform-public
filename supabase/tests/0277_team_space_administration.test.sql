-- 0277: frozen company-workspace/1.2 invite links and /1.3 administration.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
create role team_space_0277_public_probe nologin;

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error';
exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;

select set_config('s.issuer','https://team-admin.test/'||gen_random_uuid(),true);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'owner')->>'principal',true);
select set_config('s.admin',atum.matrix_resolve_principal(current_setting('s.issuer'),'admin')->>'principal',true);
select set_config('s.decline',atum.matrix_resolve_principal(current_setting('s.issuer'),'decline')->>'principal',true);
select set_config('s.resend',atum.matrix_resolve_principal(current_setting('s.issuer'),'resend')->>'principal',true);
select set_config('s.cancel',atum.matrix_resolve_principal(current_setting('s.issuer'),'cancel')->>'principal',true);
select set_config('s.expire',atum.matrix_resolve_principal(current_setting('s.issuer'),'expire')->>'principal',true);
select set_config('s.joiner',atum.matrix_resolve_principal(current_setting('s.issuer'),'joiner')->>'principal',true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('admin_person','assigned',current_setting('s.admin')::uuid,1,1),
  ('decline_person','assigned',current_setting('s.decline')::uuid,1,1),
  ('resend_person','assigned',current_setting('s.resend')::uuid,1,1),
  ('cancel_person','assigned',current_setting('s.cancel')::uuid,1,1),
  ('expire_person','assigned',current_setting('s.expire')::uuid,1,1),
  ('joiner_person','assigned',current_setting('s.joiner')::uuid,1,1);
insert into atum_private.company_creation_allowlist(principal,note)
  values(current_setting('s.owner')::uuid,'0277 pgTAP');
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Team authority'))#>>'{company,id}'),true);

select has_function('atum','company_admin_command',array['uuid','text','uuid','uuid','jsonb'],
  'the 1.3 administration RPC exists');
select has_function('atum','company_invite_link_command',array['uuid','text','uuid','uuid','uuid','jsonb','text'],
  'the 1.2 invite-link RPC exists');
with expected(signature,service_execute) as (values
  ('atum_private.company_membership_admission_epoch_default()',false),
  ('atum_private.company_workspace_owner_default()',false),
  ('atum_private.company_role_v13(uuid,uuid)',false),
  ('atum_private.company_invitation_expire(uuid,uuid)',false),
  ('atum_private.company_inviter_projection(uuid,uuid)',false),
  ('atum_private.company_invitation_projection(uuid)',false),
  ('atum_private.company_admin_snapshot(uuid,uuid)',false),
  ('atum_private.company_admin_store(uuid,uuid,text,uuid,uuid,jsonb,jsonb)',false),
  ('atum_private.company_invite_link_state(atum_private.company_invite_links,boolean)',false),
  ('atum_private.company_invite_link_summary(atum_private.company_invite_links,boolean)',false),
  ('atum.company_member_revoke_pre_0277(text,uuid,uuid,uuid,uuid,jsonb)',false),
  ('atum.company_account_deletion_pre_0277(uuid,uuid)',false),
  ('atum.company_workspace_command_v11_pre_0277(uuid,text,uuid,jsonb)',false),
  ('atum.company_workspace_command_pre_0277(uuid,text,uuid,jsonb)',false),
  ('atum.company_admin_command(uuid,text,uuid,uuid,jsonb)',true),
  ('atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text)',true),
  ('atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)',true),
  ('atum.company_account_deletion(uuid,uuid)',true),
  ('atum.company_workspace_command_v11(uuid,text,uuid,jsonb)',true),
  ('atum.company_workspace_command(uuid,text,uuid,jsonb)',true)
), roles(role_name,role_label) as (values
  ('anon','anon'),('authenticated','authenticated'),
  ('team_space_0277_public_probe','PUBLIC'),('service_role','service_role')
)
select is(has_function_privilege(role_name,signature,'EXECUTE'),
  case when role_name='service_role' then service_execute else false end,
  signature||' EXECUTE for '||role_label) from expected cross join roles;
select ok((select bool_and(relrowsecurity) from pg_class where oid in (
    'atum_private.company_invitation_attempts'::regclass,'atum_private.company_admin_requests'::regclass,
    'atum_private.company_admin_audit'::regclass,'atum_private.company_invite_links'::regclass,
    'atum_private.company_invite_link_requests'::regclass)),
  'every new authority table has RLS');
select ok(not exists(select 1 from unnest(array[
    'atum_private.company_invitation_attempts','atum_private.company_admin_requests',
    'atum_private.company_admin_audit','atum_private.company_invite_links',
    'atum_private.company_invite_link_requests']) t
  cross join unnest(array['public','anon','authenticated','service_role']) r
  where has_table_privilege(r,t,'SELECT') or has_table_privilege(r,t,'INSERT')),
  'no client or service role reads the private authority tables');
select is((select owner::text from atum_private.company_workspaces
  where principal=current_setting('s.company')::uuid),current_setting('s.owner'),
  'new workspaces designate their human creator as owner');
select is((select admission_epoch::text from atum_private.company_memberships
  where company=current_setting('s.company')::uuid and member=current_setting('s.owner')::uuid),
  '1','future active memberships start at admission epoch one');
set local role service_role;
select is((atum.company_admin_command(current_setting('s.owner')::uuid,'read',
  current_setting('s.company')::uuid,null,'{}')->>'schemaVersion'),'4',
  'service_role exercises the administration RPC under its real role');
reset role;

-- Direct invitation creation reserves capacity but does not advance authority.
select set_config('s.g0',(select generation::text from atum_private.company_workspaces
  where principal=current_setting('s.company')::uuid),true);
select set_config('s.admin_create_req',gen_random_uuid()::text,true);
select set_config('s.admin_invite',atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',current_setting('s.admin_create_req')::uuid,
    'memberHandle','admin_person','role','admin'))::text,true);
select is((select generation::text from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),
  current_setting('s.g0'),'direct invitation create does not advance authority generation');
select set_config('s.admin_inv',(current_setting('s.admin_invite')::jsonb#>>'{invitation,id}'),true);
select is(current_setting('s.admin_invite')::jsonb#>>'{invitation,state}','pending','owner creates a pending admin attempt');
select ok(not exists(select 1 from jsonb_array_elements(atum.company_admin_command(current_setting('s.owner')::uuid,
    'read',current_setting('s.company')::uuid,null,'{}')->'members') m where m->>'state'='invited'),
  '1.3 members never project the legacy invited state');
select ok(exists(select 1 from jsonb_array_elements(atum.company_admin_command(current_setting('s.owner')::uuid,
    'read',current_setting('s.company')::uuid,null,'{}')->'invitations') i where i->>'id'=current_setting('s.admin_inv')),
  'pending attempts live in the invitation projection');

select set_config('s.admin_accept_req',gen_random_uuid()::text,true);
select set_config('s.admin_accept',atum.company_admin_command(current_setting('s.admin')::uuid,'invitation-accept',
  current_setting('s.company')::uuid,current_setting('s.admin_inv')::uuid,
  jsonb_build_object('requestId',current_setting('s.admin_accept_req')::uuid,'action','accept'))::text,true);
select is((select generation::text from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),
  (current_setting('s.g0')::bigint+1)::text,'accept advances authority generation exactly once');
select ok(not (current_setting('s.admin_accept')::jsonb ? 'authorityGeneration'),
  'invitee mutation receipts do not expose authorityGeneration');
select is((atum.company_admin_command(current_setting('s.admin')::uuid,'invitation-accept',
  current_setting('s.company')::uuid,current_setting('s.admin_inv')::uuid,
  jsonb_build_object('requestId',current_setting('s.admin_accept_req')::uuid,'action','accept'))->>'replayed'),
  'true','an invitee may replay their own accepted receipt');
select is((select generation::text from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),
  (current_setting('s.g0')::bigint+1)::text,'accept replay does not advance authority again');

-- Role, transfer and policy each advance exactly once and reauthorize replay.
select set_config('s.admin_ref',atum_private.company_member_ref(current_setting('s.company')::uuid,
  current_setting('s.admin')::uuid),true);
select set_config('s.role_req',gen_random_uuid()::text,true);
select set_config('s.role_gen',(select generation::text from atum_private.company_workspaces
  where principal=current_setting('s.company')::uuid),true);
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,null,%L)',current_setting('s.owner'),'role-change',
  current_setting('s.company'),jsonb_build_object('requestId',current_setting('s.role_req')::uuid,
    'memberRef',current_setting('s.admin_ref'),'role','member','expectedAuthorityGeneration',current_setting('s.role_gen')::bigint)),
  'owner changes an active member role');
select is((select generation::text from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),
  (current_setting('s.role_gen')::bigint+1)::text,'role change advances generation once');
select is((atum.company_admin_command(current_setting('s.owner')::uuid,'role-change',current_setting('s.company')::uuid,null,
  jsonb_build_object('requestId',current_setting('s.role_req')::uuid,'memberRef',current_setting('s.admin_ref'),
    'role','member','expectedAuthorityGeneration',current_setting('s.role_gen')::bigint))->>'replayed'),'true',
  'authorized role replay returns the stored receipt');

select set_config('s.transfer_req',gen_random_uuid()::text,true);
select set_config('s.transfer_gen',(select generation::text from atum_private.company_workspaces
  where principal=current_setting('s.company')::uuid),true);
select set_config('s.transfer',atum.company_admin_command(current_setting('s.owner')::uuid,'transfer-owner',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',current_setting('s.transfer_req')::uuid,
    'targetMemberRef',current_setting('s.admin_ref'),'expectedAuthorityGeneration',current_setting('s.transfer_gen')::bigint))::text,true);
select is((select owner::text from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),
  current_setting('s.admin'),'ownership transfer moves the owner atomically');
select is((select role from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.owner')::uuid),'admin','the former owner remains admin');
select is((atum.company_admin_command(current_setting('s.owner')::uuid,'transfer-owner',current_setting('s.company')::uuid,null,
  jsonb_build_object('requestId',current_setting('s.transfer_req')::uuid,'targetMemberRef',current_setting('s.admin_ref'),
    'expectedAuthorityGeneration',current_setting('s.transfer_gen')::bigint))->>'replayed'),'true',
  'the former owner has the narrow transfer self-receipt');
select is(pg_temp.err(format('select atum.company_admin_command(%L,%L,%L,null,%L)',current_setting('s.owner'),'role-change',
  current_setting('s.company'),jsonb_build_object('requestId',current_setting('s.role_req')::uuid,
    'memberRef',current_setting('s.admin_ref'),'role','member','expectedAuthorityGeneration',current_setting('s.role_gen')::bigint))),
  'P0001/matrix_denied/','role replay reauthorizes and grants a former owner nothing');

select set_config('s.policy_req',gen_random_uuid()::text,true);
select set_config('s.policy_gen',(select generation::text from atum_private.company_workspaces
  where principal=current_setting('s.company')::uuid),true);
select is((atum.company_admin_command(current_setting('s.admin')::uuid,'policy-update',current_setting('s.company')::uuid,null,
  jsonb_build_object('requestId',current_setting('s.policy_req')::uuid,
    'policy',jsonb_build_object('channelCreation','admins_only'),
    'expectedAuthorityGeneration',current_setting('s.policy_gen')::bigint))#>>'{policy,channelCreation}'),
  'admins_only','policy update accepts the frozen nested policy shape');
select is((select generation::text from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),
  (current_setting('s.policy_gen')::bigint+1)::text,'policy update advances generation once');
select is((atum.company_admin_command(current_setting('s.admin')::uuid,'policy-update',current_setting('s.company')::uuid,null,
  jsonb_build_object('requestId',current_setting('s.policy_req')::uuid,
    'policy',jsonb_build_object('channelCreation','admins_only'),
    'expectedAuthorityGeneration',current_setting('s.policy_gen')::bigint))->>'replayed'),'true',
  'policy replay is stable');
select is(pg_temp.err(format('select atum.company_admin_command(%L,%L,%L,null,%L)',current_setting('s.admin'),'policy-update',
  current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),
    'policy',jsonb_build_object('channelCreation','members'),'expectedAuthorityGeneration',1))),
  'PT409/owner_generation_conflict/','stale policy generation is a typed conflict');

-- Decline, resend, cancel and expiry are terminal without generation bumps.
select set_config('s.flow_gen',(select generation::text from atum_private.company_workspaces
  where principal=current_setting('s.company')::uuid),true);
select set_config('s.decline_inv',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','decline_person','role','member'))#>>'{invitation,id}'),true);
select set_config('s.decline_req',gen_random_uuid()::text,true);
select ok(not (atum.company_admin_command(current_setting('s.decline')::uuid,'invitation-decline',
  current_setting('s.company')::uuid,current_setting('s.decline_inv')::uuid,
  jsonb_build_object('requestId',current_setting('s.decline_req')::uuid,'action','decline')) ? 'authorityGeneration'),
  'decline returns the invitee-safe receipt');
select is((select generation::text from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),
  current_setting('s.flow_gen'),'create and decline do not advance authority generation');
select is((atum.company_admin_command(current_setting('s.decline')::uuid,'invitation-decline',
  current_setting('s.company')::uuid,current_setting('s.decline_inv')::uuid,
  jsonb_build_object('requestId',current_setting('s.decline_req')::uuid,'action','decline'))->>'replayed'),'true',
  'decline has its narrow self receipt');

select set_config('s.resend_inv',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','resend_person','role','member'))#>>'{invitation,id}'),true);
select set_config('s.resend_req',gen_random_uuid()::text,true);
select set_config('s.resend_result',atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-resend',
  current_setting('s.company')::uuid,current_setting('s.resend_inv')::uuid,
  jsonb_build_object('requestId',current_setting('s.resend_req')::uuid))::text,true);
select ok(current_setting('s.resend_result')::jsonb#>>'{superseded,state}'='superseded'
  and current_setting('s.resend_result')::jsonb#>>'{replacement,state}'='pending'
  and current_setting('s.resend_result')::jsonb#>>'{superseded,supersededByInvitationId}'=
    current_setting('s.resend_result')::jsonb#>>'{replacement,id}',
  'resend creates one fresh attempt and links the superseded attempt');
select is((atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-resend',
  current_setting('s.company')::uuid,current_setting('s.resend_inv')::uuid,
  jsonb_build_object('requestId',current_setting('s.resend_req')::uuid))#>>'{replacement,id}'),
  current_setting('s.resend_result')::jsonb#>>'{replacement,id}','resend replay returns the same replacement id');
select is((select generation::text from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),
  current_setting('s.flow_gen'),'resend does not advance authority generation');

select set_config('s.cancel_inv',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','cancel_person','role','member'))#>>'{invitation,id}'),true);
select is((atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-cancel',
  current_setting('s.company')::uuid,current_setting('s.cancel_inv')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'action','cancel'))#>>'{invitation,state}'),
  'cancelled','an admin cancels only the pending attempt');
select is((select generation::text from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),
  current_setting('s.flow_gen'),'cancel does not advance authority generation');

select set_config('s.expire_inv',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','expire_person','role','member'))#>>'{invitation,id}'),true);
update atum_private.company_invitation_attempts set created_at=clock_timestamp()-interval '8 days',
  expires_at=clock_timestamp()-interval '1 day' where id=current_setting('s.expire_inv')::uuid;
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,null,%L)',current_setting('s.owner'),'read',
  current_setting('s.company'),'{}'),'admin read expires attempts synchronously');
select is((select state from atum_private.company_invitation_attempts where id=current_setting('s.expire_inv')::uuid),
  'expired','synchronous expiry is terminal');
select is((select state from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.expire')::uuid),'removed','expiry releases the reserved membership');
select is((select generation::text from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),
  current_setting('s.flow_gen'),'expiry does not advance authority generation');

-- Link receipts keep only digests, use one use for a new row, and gate replay by current eligibility.
select set_config('s.link1',gen_random_uuid()::text,true);
select set_config('s.link1_req',gen_random_uuid()::text,true);
select set_config('s.link1_result',atum.company_invite_link_command(current_setting('s.owner')::uuid,'create',
  current_setting('s.company')::uuid,current_setting('s.link1')::uuid,current_setting('s.link1_req')::uuid,
  jsonb_build_object('requestId',current_setting('s.link1_req')::uuid,'role','member'),repeat('a',64))::text,true);
select ok(not (current_setting('s.link1_result')::jsonb#>'{link}' ? 'url'),
  'SQL never stores or projects the raw invite-link URL');
select ok(not (atum.company_invite_link_command(current_setting('s.owner')::uuid,'create',
  current_setting('s.company')::uuid,gen_random_uuid(),current_setting('s.link1_req')::uuid,
  jsonb_build_object('requestId',current_setting('s.link1_req')::uuid,'role','member'),repeat('b',64))#>'{link}' ? 'companyId'),
  'a create replay returns summary metadata without the one-time company/url fields');
select set_config('s.link2',gen_random_uuid()::text,true);
select set_config('s.link2_req',gen_random_uuid()::text,true);
select lives_ok(format('select atum.company_invite_link_command(%L,%L,%L,%L,%L,%L,%L)',current_setting('s.owner'),
  'create',current_setting('s.company'),current_setting('s.link2'),current_setting('s.link2_req'),
  jsonb_build_object('requestId',current_setting('s.link2_req')::uuid,'role','member','maxUses',2),repeat('c',64)),
  'an active admin creates a second link');
select is((atum.company_invite_link_command(current_setting('s.joiner')::uuid,'preview',null,null,null,'{}',repeat('c',64))
  #>>'{company,id}'),current_setting('s.company'),'eligible humans may preview an active link');
select set_config('s.link_gen',(select generation::text from atum_private.company_workspaces
  where principal=current_setting('s.company')::uuid),true);
select set_config('s.redeem_req',gen_random_uuid()::text,true);
select set_config('s.redeem',atum.company_invite_link_command(current_setting('s.joiner')::uuid,'redeem',null,null,
  current_setting('s.redeem_req')::uuid,jsonb_build_object('requestId',current_setting('s.redeem_req')::uuid),repeat('c',64))::text,true);
select ok(current_setting('s.redeem')::jsonb#>>'{link,consumedNow}'='true'
  and current_setting('s.redeem')::jsonb#>>'{link,usesRemaining}'='1',
  'a new membership consumes exactly one link use');
select is((select generation::text from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),
  (current_setting('s.link_gen')::bigint+1)::text,'link admission advances authority generation once');
select ok((atum.company_invite_link_command(current_setting('s.joiner')::uuid,'redeem',null,null,
  current_setting('s.redeem_req')::uuid,jsonb_build_object('requestId',current_setting('s.redeem_req')::uuid),repeat('c',64))
  #>>'{link,replayed}')::boolean and not (atum.company_invite_link_command(current_setting('s.joiner')::uuid,'redeem',null,null,
  current_setting('s.redeem_req')::uuid,jsonb_build_object('requestId',current_setting('s.redeem_req')::uuid),repeat('c',64))
  #>>'{link,consumedNow}')::boolean,'redeem replay never consumes another use');
select is((atum.company_invite_link_command(current_setting('s.joiner')::uuid,'list',current_setting('s.company')::uuid,
  null,null,'{}',null)->'links')::text,'[]','an ordinary active member sees an empty link list');

select set_config('s.joiner_ref',atum_private.company_member_ref(current_setting('s.company')::uuid,
  current_setting('s.joiner')::uuid),true);
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'remove-member',
  current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberRef',current_setting('s.joiner_ref'))),
  'an admin removes the link-joined ordinary member');
select is(pg_temp.err(format('select atum.company_invite_link_command(%L,%L,null,null,%L,%L,%L)',current_setting('s.joiner'),
  'redeem',current_setting('s.redeem_req'),jsonb_build_object('requestId',current_setting('s.redeem_req')::uuid),repeat('c',64))),
  'P0001/invite_link_unavailable/','current eligibility is checked before stored redeem replay');
select is(pg_temp.err(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'remove-member',
  current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),'memberRef',current_setting('s.admin_ref')))),
  'PT409/last_admin/','legacy wire maps current-owner removal to its closed last_admin reason');

select * from finish();
rollback;
