-- 0354: collection bounds/pages and exact-attempt channel recovery.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
create role team_space_0354_public_probe nologin;

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql;return 'no error';exception when others then return sqlstate||'/'||sqlerrm||'/';end $$;
create function pg_temp.page(p_collection text,p_cursor jsonb,p_limit integer,p_channel uuid default null)
returns jsonb language sql as $$
  select atum.company_workspace_list_v18(current_setting('s.owner')::uuid,p_collection,
    current_setting('s.company')::uuid,p_channel,
    case when p_cursor is null then null else (p_cursor->>'rank')::integer end,
    case when p_cursor is null then null else (p_cursor->>'createdAt')::timestamptz end,
    case when p_cursor is null then null else (p_cursor->>'id')::uuid end,p_limit)
$$;

select has_function('atum','company_workspace_list_v18',
  array['uuid','text','uuid','uuid','integer','timestamp with time zone','uuid','integer'],
  'the schema-9 bounded list RPC exists');
select has_function('atum','company_channel_room_reset_unknown_create_v18',
  array['uuid','uuid','uuid','boolean'],'the exact-attempt channel recovery RPC exists');
select has_column('atum_private','company_channel_rooms','unknown_create_reset_at',
  'channel rooms retain an operator recovery audit timestamp');
select has_column('atum_private','company_channel_rooms','unknown_create_reset_attempt',
  'channel rooms retain the abandoned exact attempt');
with signatures(signature,service_execute) as (values
  ('atum.company_workspace_list_v18(uuid,text,uuid,uuid,integer,timestamp with time zone,uuid,integer)',true),
  ('atum.company_channel_room_reset_unknown_create_v18(uuid,uuid,uuid,boolean)',true),
  ('atum_private.company_channel_capacity_guard()',false),
  ('atum_private.company_conversation_capacity_guard()',false)
),roles(role_name,role_label) as (values
  ('anon','anon'),('authenticated','authenticated'),('team_space_0354_public_probe','PUBLIC'),('service_role','service_role'))
select is(has_function_privilege(role_name,signature,'EXECUTE'),
  case when role_name='service_role' then service_execute else false end,
  signature||' EXECUTE for '||role_label) from signatures cross join roles;

select set_config('s.issuer','https://collection-recovery.test/'||gen_random_uuid(),true);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'owner')->>'principal',true);
select set_config('s.member',atum.matrix_resolve_principal(current_setting('s.issuer'),'member')->>'principal',true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('collection_member','assigned',current_setting('s.member')::uuid,1,1);
insert into atum_private.company_creation_allowlist(principal,note)
  values(current_setting('s.owner')::uuid,'0354 pgTAP');
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Bounded Team'))#>>'{company,id}'),true);
select set_config('s.default_channel',(select id::text from atum_private.company_channels
  where company=current_setting('s.company')::uuid and system_key='default'),true);
select set_config('s.member_inv',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','collection_member','role','member'))#>>'{invitation,id}'),true);
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting('s.member'),
  'invitation-accept',current_setting('s.company'),current_setting('s.member_inv'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept')),'a second current member joins');

-- 101 removed member rows and channel-admission rows prove history churn does
-- not poison predecessor responses, while v1.8 still exposes every row.
with people as (
  insert into atum.principals(kind,state)
  select 'human','active' from generate_series(1,101) returning id
),numbered as (select id,row_number() over(order by id) n from people)
insert into atum_private.company_memberships(company,member,role,state,invited_by,admission_epoch,created_at)
select current_setting('s.company')::uuid,id,'member','removed',current_setting('s.owner')::uuid,1,
  clock_timestamp()-make_interval(secs=>n) from numbered;
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state,created_at,updated_at)
select m.company,current_setting('s.default_channel')::uuid,m.member,1,1,'removed',m.created_at,m.created_at
from atum_private.company_memberships m where m.company=current_setting('s.company')::uuid and m.state='removed';

select is(jsonb_array_length(atum_private.company_snapshot(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid)->'members'),100,'legacy v1 member history stays parseable at 100');
select is(jsonb_array_length(atum.company_admin_command(current_setting('s.owner')::uuid,'read',
  current_setting('s.company')::uuid,null,'{}')->'members'),100,'1.3 member history stays parseable at 100');
select ok(exists(select 1 from jsonb_array_elements(atum.company_admin_command(current_setting('s.owner')::uuid,'read',
  current_setting('s.company')::uuid,null,'{}')->'members') m where m->>'role'='owner' and m->>'state'='active'),
  'the live owner is never displaced by removed history');
select set_config('s.members1',pg_temp.page('members',null,60)::text,true);
select set_config('s.members2',pg_temp.page('members',current_setting('s.members1')::jsonb->'nextCursor',60)::text,true);
select is(jsonb_array_length(current_setting('s.members1')::jsonb->'items'),60,'member page one is bounded');
select is(jsonb_array_length(current_setting('s.members2')::jsonb->'items'),43,'member page two exposes retained history');
select is(current_setting('s.members2')::jsonb->>'nextCursor',null,'member history terminates exactly');
select is(jsonb_array_length(atum.company_channel_read_v14(current_setting('s.owner')::uuid,'members',
  current_setting('s.company')::uuid,current_setting('s.default_channel')::uuid)->'members'),100,
  'legacy channel-member history stays parseable at 100');
select set_config('s.channel_members1',pg_temp.page('channel_members',null,60,
  current_setting('s.default_channel')::uuid)::text,true);
select set_config('s.channel_members2',pg_temp.page('channel_members',
  current_setting('s.channel_members1')::jsonb->'nextCursor',60,current_setting('s.default_channel')::uuid)::text,true);
select is(jsonb_array_length(current_setting('s.channel_members1')::jsonb->'items'),60,'channel-member page one is bounded');
select is(jsonb_array_length(current_setting('s.channel_members2')::jsonb->'items'),43,
  'channel-member page two exposes retained admission history');

-- 101 terminal invitation attempts retain all history through pages.
insert into atum_private.company_invitation_attempts
  (id,company,target,target_handle,role,state,inviter,created_at,expires_at,completed_at,authority_generation)
select gen_random_uuid(),current_setting('s.company')::uuid,current_setting('s.member')::uuid,'collection_member',
  'member','declined',current_setting('s.owner')::uuid,clock_timestamp()-make_interval(secs=>g),
  clock_timestamp()+interval '1 day',clock_timestamp(),1 from generate_series(1,101) g;
select is(jsonb_array_length(atum.company_admin_command(current_setting('s.owner')::uuid,'read',
  current_setting('s.company')::uuid,null,'{}')->'invitations'),100,'legacy invitation history stays parseable at 100');
select set_config('s.invitations1',pg_temp.page('invitations',null,60)::text,true);
select set_config('s.invitations2',pg_temp.page('invitations',
  current_setting('s.invitations1')::jsonb->'nextCursor',60)::text,true);
select is(jsonb_array_length(current_setting('s.invitations1')::jsonb->'items'),60,'invitation page one is bounded');
select is(jsonb_array_length(current_setting('s.invitations2')::jsonb->'items'),42,
  'invitation page two includes the accepted join attempt plus terminal churn');

-- 101 revoked links are bounded on the old list and complete on v1.8.
insert into atum_private.company_invite_links(id,company,token_digest,created_by,created_at,expires_at,max_uses,revoked_at)
select gen_random_uuid(),current_setting('s.company')::uuid,encode(extensions.digest(convert_to('link-'||g,'UTF8'),'sha256'),'hex'),
  current_setting('s.owner')::uuid,clock_timestamp()-make_interval(secs=>g),clock_timestamp()+interval '1 day',10,clock_timestamp()
from generate_series(1,101) g;
select is(jsonb_array_length(atum.company_invite_link_command(current_setting('s.owner')::uuid,'list',
  current_setting('s.company')::uuid,null,null,'{}',null)->'links'),100,'legacy invite-link history stays parseable at 100');
select set_config('s.links1',pg_temp.page('invite_links',null,60)::text,true);
select set_config('s.links2',pg_temp.page('invite_links',current_setting('s.links1')::jsonb->'nextCursor',60)::text,true);
select is(jsonb_array_length(current_setting('s.links1')::jsonb->'items'),60,'invite-link page one is bounded');
select is(jsonb_array_length(current_setting('s.links2')::jsonb->'items'),41,'invite-link page two exposes retained history');

-- The two protected defaults do not consume the 100 user-creatable slots.
select set_config('s.onboarding_capacity',(exists(select 1 from information_schema.columns
  where table_schema='atum_private' and table_name='company_channels' and column_name='onboarding_role'))::text,true);
insert into atum_private.company_channels(company,display_name,visibility,state,created_by,created_at)
select current_setting('s.company')::uuid,'channel-'||lpad(g::text,3,'0'),'public','active',
  current_setting('s.owner')::uuid,clock_timestamp()-make_interval(secs=>g) from generate_series(
    1,case when current_setting('s.onboarding_capacity')::boolean then 100 else 99 end) g;
select is((select count(*)::text from atum_private.company_channels c where company=current_setting('s.company')::uuid
  and system_key is null and to_jsonb(c)->>'onboarding_role' is null),
  case when current_setting('s.onboarding_capacity')::boolean then '100' else '99' end,
  'the current schema exposes its complete user-created channel allowance');
select is((select count(*)::text from atum_private.company_channels where company=current_setting('s.company')::uuid),
  case when current_setting('s.onboarding_capacity')::boolean then '102' else '100' end,
  'the physical collection also retains the server-created defaults');
select is(pg_temp.err(format('insert into atum_private.company_channels(company,display_name,visibility,state,created_by)
  values(%L,%L,%L,%L,%L)',current_setting('s.company'),'channel-101','public','active',current_setting('s.owner'))),
  'PT409/channel_limit_reached/','channel 101 is refused before insertion');
select is(jsonb_array_length(atum.company_channel_read_v14(current_setting('s.owner')::uuid,'browse',
  current_setting('s.company')::uuid,null)->'channels'),100,'1.4 browse remains parseable at the cap');
select is(jsonb_array_length(atum.company_channel_read_v16(current_setting('s.owner')::uuid,'browse',
  current_setting('s.company')::uuid,null)->'channels'),100,'1.6 browse remains parseable at the cap');
select set_config('s.channels1',pg_temp.page('public_channels',null,60)::text,true);
select set_config('s.channels2',pg_temp.page('public_channels',current_setting('s.channels1')::jsonb->'nextCursor',60)::text,true);
select is(jsonb_array_length(current_setting('s.channels1')::jsonb->'items'),60,'channel page one is bounded');
select is(jsonb_array_length(current_setting('s.channels2')::jsonb->'items'),
  case when current_setting('s.onboarding_capacity')::boolean then 42 else 40 end,
  'channel page two includes every current default');

-- 100 distinct conversations are allowed; an exact reuse remains allowed at
-- capacity while conversation 101 is refused before any participant rows.
create function pg_temp.open_exact_dm() returns text language sql as $$
  select atum.company_conversation_command_v15(current_setting('s.owner')::uuid,'open',
    current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
      'participantMemberRefs',jsonb_build_array(
        atum_private.company_member_ref(current_setting('s.company')::uuid,current_setting('s.owner')::uuid),
        atum_private.company_member_ref(current_setting('s.company')::uuid,current_setting('s.member')::uuid))))
    #>>'{conversation,id}'
$$;
select pg_temp.open_exact_dm() as existing_dm \gset
insert into atum_private.company_conversations(company,kind,participant_digest,state,created_by,created_at)
select current_setting('s.company')::uuid,'dm',lpad(to_hex(g),64,'0'),'active',current_setting('s.owner')::uuid,
  clock_timestamp()-make_interval(secs=>g) from generate_series(1,99) g;
insert into atum_private.company_conversation_participants(company,conversation,member,admission_epoch)
select c.company,c.id,m.member,m.admission_epoch from atum_private.company_conversations c
cross join lateral (select member,admission_epoch from atum_private.company_memberships
  where company=c.company and state='active' order by member limit 2) m
where c.company=current_setting('s.company')::uuid and c.id<>:'existing_dm'::uuid;
select is((select count(*)::text from atum_private.company_conversations where company=current_setting('s.company')::uuid),'100',
  'a company reaches exactly 100 total conversations');
select is(pg_temp.err(format('insert into atum_private.company_conversations(company,kind,participant_digest,state,created_by)
  values(%L,%L,%L,%L,%L)',current_setting('s.company'),'dm',repeat('f',64),'active',current_setting('s.owner'))),
  'PT409/conversation_limit_reached/','conversation 101 is refused before insertion');
select is(pg_temp.open_exact_dm(),:'existing_dm','an existing exact participant-set row remains reusable at capacity');
select is(jsonb_array_length(atum.company_conversation_read_v15(current_setting('s.owner')::uuid,'directory',
  current_setting('s.company')::uuid,null)->'conversations'),100,'1.5 conversation directory remains parseable at the cap');
select set_config('s.conversations1',pg_temp.page('conversations',null,60)::text,true);
select set_config('s.conversations2',pg_temp.page('conversations',
  current_setting('s.conversations1')::jsonb->'nextCursor',60)::text,true);
select is(jsonb_array_length(current_setting('s.conversations1')::jsonb->'items'),60,'conversation page one is bounded');
select is(jsonb_array_length(current_setting('s.conversations2')::jsonb->'items'),40,
  'conversation page two completes the directory');

-- Lost begin-create reply: begin commits unknown, no Matrix room exists,
-- exact-attempt recovery after the quiet window re-arms once, and only the new
-- attempt can bind one usable room.
-- The history assertions above are complete; remove their synthetic admission
-- rows so this independent lifecycle proof stays below the existing 100-person
-- room-plan bound.
delete from atum_private.company_channel_admissions
  where company=current_setting('s.company')::uuid
    and channel=current_setting('s.default_channel')::uuid
    and member in (select member from atum_private.company_memberships
      where company=current_setting('s.company')::uuid and state='removed');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('s.owner'),
  current_setting('s.issuer'),'owner','@owner:collection-recovery.test'),'owner has a Matrix identity');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('s.member'),
  current_setting('s.issuer'),'member','@member:collection-recovery.test'),'member has a Matrix identity');
select set_config('s.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('s.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('s.controller')::uuid,repeat('d',64));
select lives_ok(format('select atum.company_channel_manager_assign(%L,%L,%L,%L,%L)',
  current_setting('s.controller'),repeat('d',64),current_setting('s.issuer'),'COLLECTIONRECOVERY',
  '@manager:collection-recovery.test'),'room manager is assigned');
update atum_private.company_channel_manager set session_state='active',session_id='COLLECTIONRECOVERYSESSION',
  session_expires=clock_timestamp()+interval '1 hour',trust='active';
select set_config('s.executor',(select executor::text from atum_private.company_channel_manager where singleton),true);
select set_config('s.holder',gen_random_uuid()::text,true);
select set_config('s.lease',atum.company_channel_manager_controller(current_setting('s.controller')::uuid,repeat('d',64),
  current_setting('s.executor')::uuid,jsonb_build_object('operation','lease-acquire','holderId',
    current_setting('s.holder')::uuid,'assignmentEpoch',1))#>>'{leaseToken}',true);
select set_config('s.plan',atum.company_channel_room_lifecycle_v11(current_setting('s.controller')::uuid,repeat('d',64),
  current_setting('s.company')::uuid,current_setting('s.default_channel')::uuid,
  jsonb_build_object('operation','plan'))::text,true);
select set_config('s.old_attempt',current_setting('s.plan')::jsonb->>'attemptId',true);
select set_config('s.begin',atum.company_channel_room_lifecycle_v11(current_setting('s.controller')::uuid,repeat('d',64),
  current_setting('s.company')::uuid,current_setting('s.default_channel')::uuid,jsonb_build_object(
    'operation','begin-create','attemptId',current_setting('s.old_attempt')::uuid,
    'authorityGeneration',(current_setting('s.plan')::jsonb->>'companyGeneration')::bigint,
    'channelGeneration',(current_setting('s.plan')::jsonb->>'channelGeneration')::bigint,
    'managerAssignmentEpoch',1,'holderId',current_setting('s.holder')::uuid,
    'leaseToken',current_setting('s.lease')))::text,true);
select is(current_setting('s.begin')::jsonb->>'createAllowed','true','the lost begin reply commits one unknown attempt');
select is(pg_temp.err(format('select atum.company_channel_room_reset_unknown_create_v18(%L,%L,%L,true)',
  current_setting('s.company'),current_setting('s.default_channel'),current_setting('s.old_attempt'))),
  'P0001/matrix_denied/','the unknown attempt cannot reset inside the quiet window');
update atum_private.company_channel_rooms set updated_at=clock_timestamp()-interval '11 minutes'
  where company=current_setting('s.company')::uuid and channel=current_setting('s.default_channel')::uuid;
select is(pg_temp.err(format('select atum.company_channel_room_reset_unknown_create_v18(%L,%L,%L,false)',
  current_setting('s.company'),current_setting('s.default_channel'),current_setting('s.old_attempt'))),
  'P0001/matrix_denied/','recovery requires an explicit provider-absence statement');
select set_config('s.reset',atum.company_channel_room_reset_unknown_create_v18(current_setting('s.company')::uuid,
  current_setting('s.default_channel')::uuid,current_setting('s.old_attempt')::uuid,true)::text,true);
select isnt(current_setting('s.reset')::jsonb->>'attemptId',current_setting('s.old_attempt'),
  'recovery generates a fresh exact attempt');
select is((select unknown_create_reset_attempt::text from atum_private.company_channel_rooms
  where company=current_setting('s.company')::uuid and channel=current_setting('s.default_channel')::uuid),
  current_setting('s.old_attempt'),'the abandoned attempt is retained for audit');
select set_config('s.new_attempt',current_setting('s.reset')::jsonb->>'attemptId',true);
select is(pg_temp.err(format('select atum.company_channel_room_lifecycle_v11(%L,%L,%L,%L,%L)',
  current_setting('s.controller'),repeat('d',64),current_setting('s.company'),current_setting('s.default_channel'),
  jsonb_build_object('operation','begin-create','attemptId',current_setting('s.old_attempt')::uuid,
    'authorityGeneration',(current_setting('s.plan')::jsonb->>'companyGeneration')::bigint,
    'channelGeneration',(current_setting('s.plan')::jsonb->>'channelGeneration')::bigint,
    'managerAssignmentEpoch',1,'holderId',current_setting('s.holder')::uuid,'leaseToken',current_setting('s.lease')))),
  'P0001/matrix_denied/','the abandoned attempt can never begin after recovery');
select is((atum.company_channel_room_lifecycle_v11(current_setting('s.controller')::uuid,repeat('d',64),
  current_setting('s.company')::uuid,current_setting('s.default_channel')::uuid,jsonb_build_object(
    'operation','begin-create','attemptId',current_setting('s.new_attempt')::uuid,
    'authorityGeneration',(current_setting('s.plan')::jsonb->>'companyGeneration')::bigint,
    'channelGeneration',(current_setting('s.plan')::jsonb->>'channelGeneration')::bigint,
    'managerAssignmentEpoch',1,'holderId',current_setting('s.holder')::uuid,
    'leaseToken',current_setting('s.lease')))->>'createAllowed'),'true','the recovered attempt may create exactly once');
select lives_ok(format('select atum.company_channel_room_lifecycle_v11(%L,%L,%L,%L,%L)',
  current_setting('s.controller'),repeat('d',64),current_setting('s.company'),current_setting('s.default_channel'),
  jsonb_build_object('operation','bind','attemptId',current_setting('s.new_attempt')::uuid,
    'authorityGeneration',(current_setting('s.plan')::jsonb->>'companyGeneration')::bigint,
    'channelGeneration',(current_setting('s.plan')::jsonb->>'channelGeneration')::bigint,
    'managerAssignmentEpoch',1,'holderId',current_setting('s.holder')::uuid,'leaseToken',current_setting('s.lease'),
    'roomId','!general:collection-recovery.test','roomDigest',repeat('f',64))),
  'the fresh exact attempt binds the one discovered room');
select is((select count(*)::text from atum_private.company_channel_rooms where company=current_setting('s.company')::uuid
  and channel=current_setting('s.default_channel')::uuid and room='!general:collection-recovery.test'),'1',
  'lost-reply recovery reaches exactly one usable channel-room binding');
select is(pg_temp.err(format('select atum.company_channel_room_reset_unknown_create_v18(%L,%L,%L,true)',
  current_setting('s.company'),current_setting('s.default_channel'),current_setting('s.new_attempt'))),
  'P0001/matrix_denied/','a bound attempt cannot be re-armed');

select * from finish();
rollback;
