-- 0282: company-workspace/1.6 joinable browse and invitee-only directory.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
create role team_space_0282_public_probe nologin;

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error'; exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;

select has_function('atum','company_channel_read_v16',array['uuid','text','uuid','uuid'],
  'the schema-version-7 browse RPC exists');
select has_function('atum','company_invitation_self_read_v16',array['uuid'],
  'the caller-scoped invitation RPC exists');
select ok((select bool_and(prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}') from pg_proc
  where oid in ('atum.company_channel_read_v16(uuid,text,uuid,uuid)'::regprocedure,
    'atum.company_invitation_self_read_v16(uuid)'::regprocedure)),
  'both read RPCs are SECURITY DEFINER with a pinned search path');

with expected(signature) as (values
  ('atum.company_channel_read_v16(uuid,text,uuid,uuid)'),
  ('atum.company_invitation_self_read_v16(uuid)')
), roles(role_name,role_label,allowed) as (values
  ('anon','anon',false),('authenticated','authenticated',false),
  ('team_space_0282_public_probe','PUBLIC',false),('service_role','service_role',true)
)
select is(has_function_privilege(role_name,signature,'EXECUTE'),allowed,
  signature||' EXECUTE for '||role_label) from expected cross join roles;

select set_config('s.issuer','https://team-space-0282.test/'||gen_random_uuid(),true);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'owner')->>'principal',true);
select set_config('s.invitee',atum.matrix_resolve_principal(current_setting('s.issuer'),'invitee')->>'principal',true);
select set_config('s.other',atum.matrix_resolve_principal(current_setting('s.issuer'),'other')->>'principal',true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('a1a2_invitee','assigned',current_setting('s.invitee')::uuid,1,1),
  ('a1a2_other','assigned',current_setting('s.other')::uuid,1,1);
insert into atum_private.company_creation_allowlist(principal,note)
  values(current_setting('s.owner')::uuid,'0282');
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','A1 A2 Company'))#>>'{company,id}'),true);
select set_config('s.invitation',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','a1a2_invitee','role','member'))#>>'{invitation,id}'),true);
select set_config('s.other_invitation',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','a1a2_other','role','admin'))#>>'{invitation,id}'),true);

select is((atum.company_invitation_self_read_v16(current_setting('s.invitee')::uuid)->>'schemaVersion'),'7',
  'invitee read returns schemaVersion 7');
select is(jsonb_array_length(atum.company_invitation_self_read_v16(current_setting('s.invitee')::uuid)->'invitations'),1,
  'invitee sees exactly their own pending invitation');
select is((atum.company_invitation_self_read_v16(current_setting('s.invitee')::uuid)#>>'{invitations,0,id}'),
  current_setting('s.invitation'),'invitee receives the ID required by accept or decline');
select is((atum.company_invitation_self_read_v16(current_setting('s.invitee')::uuid)#>>'{invitations,0,companyId}'),
  current_setting('s.company'),'invitee receives the company route ID');
select is((atum.company_invitation_self_read_v16(current_setting('s.invitee')::uuid)#>>'{invitations,0,companyDisplayName}'),
  'A1 A2 Company','invitee receives the bounded company display name');
select is((atum.company_invitation_self_read_v16(current_setting('s.invitee')::uuid)#>>'{invitations,0,role}'),
  'member','invitee receives only their offered role');
select is((select jsonb_agg(key order by key) from jsonb_object_keys(
  atum.company_invitation_self_read_v16(current_setting('s.invitee')::uuid)->'invitations'->0) key),
  '["companyDisplayName", "companyId", "expiresAt", "id", "role"]'::jsonb,
  'invitee item has exactly the frozen five fields');
select ok(not exists(select 1 from jsonb_array_elements(
  atum.company_invitation_self_read_v16(current_setting('s.other')::uuid)->'invitations') item
  where item->>'id'=current_setting('s.invitation')),
  'another user cannot read someone else''s invitation');
select ok(not exists(select 1 from jsonb_array_elements(
  atum.company_invitation_self_read_v16(current_setting('s.invitee')::uuid)->'invitations') item
  where item->>'id'=current_setting('s.other_invitation')),
  'the invitee response contains no other invitee''s data');

select lives_ok(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting('s.owner'),
  'invitation-cancel',current_setting('s.company'),current_setting('s.invitation'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','cancel')),
  'the owner cancels the caller invitation through the real lifecycle');
select ok(not exists(select 1 from jsonb_array_elements(
  atum.company_invitation_self_read_v16(current_setting('s.invitee')::uuid)->'invitations') item
  where item->>'id'=current_setting('s.invitation')),
  'cancelled invitations are excluded from the caller directory');

select set_config('s.resend_invitation',(atum.company_admin_command(current_setting('s.owner')::uuid,
  'invitation-create',current_setting('s.company')::uuid,null,jsonb_build_object(
    'requestId',gen_random_uuid(),'memberHandle','a1a2_invitee','role','member'))#>>'{invitation,id}'),true);
select set_config('s.resend_result',atum.company_admin_command(current_setting('s.owner')::uuid,
  'invitation-resend',current_setting('s.company')::uuid,current_setting('s.resend_invitation')::uuid,
  jsonb_build_object('requestId',gen_random_uuid()))::text,true);
select set_config('s.replacement_invitation',current_setting('s.resend_result')::jsonb#>>'{replacement,id}',true);
select ok(not exists(select 1 from jsonb_array_elements(
    atum.company_invitation_self_read_v16(current_setting('s.invitee')::uuid)->'invitations') item
    where item->>'id'=current_setting('s.resend_invitation'))
  and exists(select 1 from jsonb_array_elements(
    atum.company_invitation_self_read_v16(current_setting('s.invitee')::uuid)->'invitations') item
    where item->>'id'=current_setting('s.replacement_invitation')),
  'superseded invitations are excluded while their pending replacement remains visible');

update atum_private.company_invitation_attempts
  set created_at=clock_timestamp()-interval '8 days',expires_at=clock_timestamp()-interval '1 day'
  where id=current_setting('s.replacement_invitation')::uuid;
select is(jsonb_array_length(atum.company_invitation_self_read_v16(current_setting('s.invitee')::uuid)->'invitations'),0,
  'synchronous expiry removes the attempt from the caller directory');
select is((select state from atum_private.company_invitation_attempts
  where id=current_setting('s.replacement_invitation')::uuid),'expired','the existing invitation lifecycle records expiry');

select is(pg_temp.err(format('select atum.company_channel_read_v16(%L,%L,%L,null)',
  current_setting('s.other'),'browse',current_setting('s.company'))),
  'P0001/matrix_denied/','a non-member cannot browse public company channels');

select is((atum.company_channel_read_v16(current_setting('s.owner')::uuid,'browse',
  current_setting('s.company')::uuid,null)->>'schemaVersion'),'7','wire 1.6 browse returns schemaVersion 7');
select is((atum.company_channel_read_v16(current_setting('s.owner')::uuid,'browse',
  current_setting('s.company')::uuid,null)#>>'{channels,0,channelGeneration}'),
  (select generation::text from atum_private.company_channels
    where company=current_setting('s.company')::uuid and system_key='default'),
  'browse returns the exact channel generation required by join');
select ok(not (atum.company_channel_read_v14(current_setting('s.owner')::uuid,'browse',
  current_setting('s.company')::uuid,null)->'channels'->0 ? 'channelGeneration'),
  'wire 1.4 keeps its exact old browse summary');
select is(pg_temp.err(format('select atum.company_channel_read_v16(%L,%L,%L,null)',
  current_setting('s.owner'),'directory',current_setting('s.company'))),
  'P0001/matrix_invalid/','the 1.6 browse RPC refuses unsupported operations');

select lives_ok(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting('s.other'),
  'invitation-accept',current_setting('s.company'),current_setting('s.other_invitation'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept')),
  'the second invitee becomes an active company member');
select set_config('s.public_channel',(atum.company_channel_command_v14(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'operation','create','displayName','Generation fence','visibility','public'))#>>'{channelId}'),true);
select set_config('s.public_generation',(select generation::text from atum_private.company_channels
  where id=current_setting('s.public_channel')::uuid),true);
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',
  current_setting('s.other'),current_setting('s.company'),current_setting('s.public_channel'),
  jsonb_build_object('requestId',gen_random_uuid(),'operation','join',
    'expectedChannelGeneration',current_setting('s.public_generation')::bigint-1))),
  'PT409/admission_generation_conflict/','join refuses a stale browse generation');
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',
  current_setting('s.other'),current_setting('s.company'),current_setting('s.public_channel'),
  jsonb_build_object('requestId',gen_random_uuid(),'operation','join',
    'expectedChannelGeneration',current_setting('s.public_generation')::bigint+1))),
  'PT409/admission_generation_conflict/','join refuses a future browse generation');

select set_config('s.join_request',gen_random_uuid()::text,true);
set local role service_role;
select set_config('s.join_result',atum.company_channel_command_v14(
  current_setting('s.other')::uuid,current_setting('s.company')::uuid,current_setting('s.public_channel')::uuid,
  jsonb_build_object('requestId',current_setting('s.join_request')::uuid,'operation','join',
    'expectedChannelGeneration',current_setting('s.public_generation')::bigint))::text,true);
select set_config('s.join_replay',atum.company_channel_command_v14(
  current_setting('s.other')::uuid,current_setting('s.company')::uuid,current_setting('s.public_channel')::uuid,
  jsonb_build_object('requestId',current_setting('s.join_request')::uuid,'operation','join',
    'expectedChannelGeneration',current_setting('s.public_generation')::bigint))::text,true);
reset role;
select is(current_setting('s.join_result')::jsonb->>'replayed','false',
  'the service-role route applies one public-channel join immediately');
select is(current_setting('s.join_replay')::jsonb->>'replayed','true',
  'an exact public-channel join replay returns the stored receipt');
select is((select count(*)::integer from atum_private.company_channel_admissions
    where company=current_setting('s.company')::uuid and channel=current_setting('s.public_channel')::uuid
      and member=current_setting('s.other')::uuid and state='active'),1,
  'the replay creates no second admission');

select set_config('s.retired_invitation',(atum.company_admin_command(current_setting('s.owner')::uuid,
  'invitation-create',current_setting('s.company')::uuid,null,jsonb_build_object(
    'requestId',gen_random_uuid(),'memberHandle','a1a2_invitee','role','member'))#>>'{invitation,id}'),true);
update atum_private.company_workspaces set retired_at=clock_timestamp()
  where principal=current_setting('s.company')::uuid;
select is((select state from atum_private.company_invitation_attempts
  where id=current_setting('s.retired_invitation')::uuid),'pending',
  'retired-company exclusion is tested against a still-pending attempt');
select ok(not exists(select 1 from jsonb_array_elements(
  atum.company_invitation_self_read_v16(current_setting('s.invitee')::uuid)->'invitations') item
  where item->>'id'=current_setting('s.retired_invitation')),
  'pending invitations for a retired company are excluded');

set local role service_role;
select is((atum.company_invitation_self_read_v16(current_setting('s.other')::uuid)->>'schemaVersion'),'7',
  'service_role exercises the invitation read under its real role');
reset role;

select * from finish();
rollback;
