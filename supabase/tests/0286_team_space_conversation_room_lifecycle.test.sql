begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create role team_space_0286_public_probe nologin;
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error'; exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;
create function pg_temp.lifecycle(p_operation text,p_extra jsonb default '{}'::jsonb) returns jsonb language sql as $$
  select atum.company_conversation_room_lifecycle_v12(
    current_setting('s.controller')::uuid,repeat('d',64),current_setting('s.company')::uuid,
    current_setting('s.target')::jsonb,
    jsonb_build_object('schemaVersion',2,'operation',p_operation,'companyId',current_setting('s.company')::uuid,
      'target',current_setting('s.target')::jsonb,'assignmentEpoch',1)||p_extra)
$$;
create function pg_temp.reconcile() returns jsonb language plpgsql as $$
declare v_plan jsonb;v_invited jsonb;v_banned jsonb;v_possible jsonb;
begin
  v_plan:=atum.company_room_target_plan_v12(current_setting('s.controller')::uuid,repeat('d',64),
    current_setting('s.company')::uuid,current_setting('s.target')::jsonb,1);
  select coalesce(jsonb_agg(to_jsonb(e->>'memberRef') order by e->>'memberRef'),'[]'::jsonb)
    into v_invited from jsonb_array_elements(v_plan->'desiredRecipients') e;
  select coalesce(jsonb_agg(to_jsonb(e->>'memberRef') order by e->>'memberRef'),'[]'::jsonb)
    into v_banned from jsonb_array_elements(v_plan->'exclusions') e where e ? 'userId';
  select coalesce(jsonb_agg(to_jsonb(e->>'userId') order by e->>'userId'),'[]'::jsonb)
    into v_possible from jsonb_array_elements(v_plan->'possibleGrants') e;
  return atum.company_room_target_reconciled_v12(current_setting('s.controller')::uuid,repeat('d',64),
    current_setting('s.company')::uuid,current_setting('s.target')::jsonb,
    jsonb_build_object('schemaVersion',3,'companyId',current_setting('s.company')::uuid,
      'target',current_setting('s.target')::jsonb,'planGeneration',(v_plan->>'planGeneration')::bigint,
      'invitedMemberRefs',v_invited,'bannedMemberRefs',v_banned,
      'witnessedPossibleGrantUserIds',v_possible,
      'metadataRevision',(v_plan#>>'{metadata,metadataRevision}')::bigint,'policyWitness',repeat('e',64),
      'fence',jsonb_build_object('assignmentEpoch',1,'holderId',current_setting('s.holder')::uuid,
        'leaseToken',current_setting('s.lease'))));
end $$;

select has_column('atum_private','company_conversation_rooms','attempt','conversation rooms have one durable create attempt');
select has_column('atum_private','company_conversation_rooms','create_state','conversation rooms retain crash-safe create state');
select has_column('atum_private','company_conversation_rooms','room_digest','conversation rooms bind exact immutable metadata');
select has_column('atum_private','company_conversation_rooms','unknown_create_reset_at',
  'conversation rooms retain an operator reset audit witness');
select has_table('atum_private','company_member_removal_conversations',
  'conversation removals have a private per-room witness ledger');
select has_function('atum','company_conversation_room_work_v12',array['uuid','text','uuid','uuid'],
  'the controller can discover due conversation targets');
select has_function('atum','company_conversation_room_lifecycle_v12',array['uuid','text','uuid','jsonb','jsonb'],
  'the controller can plan, begin and bind conversation rooms');
select has_function('atum','company_conversation_room_reset_unknown_create_v12',array['uuid','uuid','uuid','boolean'],
  'an operator can re-arm a proven-absent unknown create');
with signatures(signature,service_execute) as (values
  ('atum_private.company_conversation_room_lifecycle_projection_v12(atum_private.company_channel_manager,uuid,jsonb,jsonb,atum_private.company_conversation_rooms)',false),
  ('atum.company_conversation_room_work_v12(uuid,text,uuid,uuid)',true),
  ('atum.company_conversation_room_lifecycle_v12(uuid,text,uuid,jsonb,jsonb)',true),
  ('atum.company_conversation_room_reset_unknown_create_v12(uuid,uuid,uuid,boolean)',true)
), roles(role_name,role_label) as (values
  ('anon','anon'),('authenticated','authenticated'),('team_space_0286_public_probe','PUBLIC'),('service_role','service_role')
)
select is(has_function_privilege(role_name,signature,'EXECUTE'),
  case when role_name='service_role' then service_execute else false end,
  signature||' EXECUTE for '||role_label) from signatures cross join roles;

select set_config('s.issuer','https://conversation-lifecycle.test/'||gen_random_uuid(),true);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'owner')->>'principal',true);
select set_config('s.member',atum.matrix_resolve_principal(current_setting('s.issuer'),'member')->>'principal',true);
select set_config('s.outsider',atum.matrix_resolve_principal(current_setting('s.issuer'),'outsider')->>'principal',true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('room_member_0286','assigned',current_setting('s.member')::uuid,1,1),
  ('room_outsider_0286','assigned',current_setting('s.outsider')::uuid,1,1);
insert into atum_private.company_creation_allowlist(principal,note)
  values(current_setting('s.owner')::uuid,'0286');
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Conversation lifecycle'))#>>'{company,id}'),true);
select set_config('s.member_inv',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','room_member_0286','role','member'))#>>'{invitation,id}'),true);
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting('s.member'),
  'invitation-accept',current_setting('s.company'),current_setting('s.member_inv'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept')),'conversation participant joins the company');
select set_config('s.outsider_inv',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'memberHandle','room_outsider_0286','role','member'))#>>'{invitation,id}'),true);
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting('s.outsider'),
  'invitation-accept',current_setting('s.company'),current_setting('s.outsider_inv'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept')),'non-participant joins only the company');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('s.owner'),
  current_setting('s.issuer'),'owner','@owner:conversation-lifecycle.test'),'owner has one Matrix identity');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('s.member'),
  current_setting('s.issuer'),'member','@member:conversation-lifecycle.test'),'member has one Matrix identity');
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',current_setting('s.outsider'),
  current_setting('s.issuer'),'outsider','@outsider:conversation-lifecycle.test'),'non-participant has one Matrix identity');

select set_config('s.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('s.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('s.controller')::uuid,repeat('d',64));
select lives_ok(format('select atum.company_channel_manager_assign(%L,%L,%L,%L,%L)',
  current_setting('s.controller'),repeat('d',64),current_setting('s.issuer'),'CONVERSATIONLIFECYCLE',
  '@manager:conversation-lifecycle.test'),'room manager is assigned');
select set_config('s.executor',(select executor::text from atum_private.company_channel_manager where singleton),true);
select set_config('s.holder',gen_random_uuid()::text,true);
select set_config('s.lease',atum.company_channel_manager_controller(current_setting('s.controller')::uuid,repeat('d',64),
  current_setting('s.executor')::uuid,jsonb_build_object('operation','lease-acquire','holderId',
    current_setting('s.holder')::uuid,'assignmentEpoch',1))#>>'{leaseToken}',true);
select set_config('s.owner_ref',atum_private.company_member_ref(current_setting('s.company')::uuid,
  current_setting('s.owner')::uuid),true);
select set_config('s.member_ref',atum_private.company_member_ref(current_setting('s.company')::uuid,
  current_setting('s.member')::uuid),true);
select set_config('s.open',atum.company_conversation_command_v15(current_setting('s.owner')::uuid,'open',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
    'participantMemberRefs',jsonb_build_array(current_setting('s.owner_ref'),current_setting('s.member_ref'))))::text,true);
select set_config('s.conversation',current_setting('s.open')::jsonb#>>'{conversation,id}',true);
select set_config('s.dm',current_setting('s.conversation'),true);
select set_config('s.dm_digest',current_setting('s.open')::jsonb#>>'{conversation,participantSetDigest}',true);
select set_config('s.target',jsonb_build_object('kind','conversation',
  'conversationId',current_setting('s.conversation')::uuid,'conversationKind','dm',
  'participantSetDigest',current_setting('s.open')::jsonb#>>'{conversation,participantSetDigest}')::text,true);

select is(pg_temp.err(format('select atum.company_conversation_command_v15(%L,%L,%L,null,%L)',
  current_setting('s.outsider'),'open',current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),
    'participantMemberRefs',jsonb_build_array(current_setting('s.owner_ref'),current_setting('s.member_ref'))))),
  'P0001/participant_unavailable/','a non-participant cannot claim another pair as its conversation');
select is(pg_temp.err(format('select atum.company_conversation_read_v15(%L,%L,%L,%L)',
  current_setting('s.outsider'),'read',current_setting('s.company'),current_setting('s.conversation'))),
  'P0001/conversation_unavailable/','a company member outside the participant set cannot read the conversation');
select is(pg_temp.err(format('select atum.company_conversation_room_work_v12(%L,%L,null,null)',
  current_setting('s.controller'),repeat('x',64))),
  'P0001/matrix_denied/','work discovery refuses a non-current controller credential');
select is(pg_temp.err(format('select atum.company_conversation_room_work_v12(%L,%L,%L,null)',
  current_setting('s.controller'),repeat('d',64),current_setting('s.company'))),
  'P0001/matrix_denied/','work discovery refuses a half cursor');
select set_config('s.work',atum.company_conversation_room_work_v12(current_setting('s.controller')::uuid,
  repeat('d',64),null,null)::text,true);
select is(jsonb_array_length(current_setting('s.work')::jsonb->'items'),1,
  'new conversation is claimed by the work scan');
select is(current_setting('s.work')::jsonb#>>'{items,0,target,conversationId}',current_setting('s.conversation'),
  'work claim carries the exact conversation target');

select set_config('s.plan',pg_temp.lifecycle('plan')::text,true);
select is(current_setting('s.plan')::jsonb->>'state','new','the first lifecycle plan is createable');
select matches(current_setting('s.plan')::jsonb->>'attemptId','^[a-f0-9-]{36}$','the create attempt is durable and opaque');
select is(current_setting('s.plan')::jsonb->>'roomId',null,'an unattempted conversation has no room binding');
select set_config('s.attempt',current_setting('s.plan')::jsonb->>'attemptId',true);
select is(pg_temp.err(format('select pg_temp.lifecycle(%L,%L)', 'begin_create',
  jsonb_build_object('attemptId',current_setting('s.attempt')::uuid,
    'planGeneration',(current_setting('s.plan')::jsonb->>'targetGeneration')::bigint,
    'holderId',current_setting('s.holder')::uuid,'leaseToken',repeat('z',64)))),
  'P0001/matrix_denied/','begin-create is fenced by the exact live manager lease');
select set_config('s.begin',pg_temp.lifecycle('begin_create',jsonb_build_object(
  'attemptId',current_setting('s.attempt')::uuid,
  'planGeneration',(current_setting('s.plan')::jsonb->>'targetGeneration')::bigint,
  'holderId',current_setting('s.holder')::uuid,'leaseToken',current_setting('s.lease')))::text,true);
select is(current_setting('s.begin')::jsonb->>'state','unknown','begin-create persists unknown before Matrix creation');
select is(current_setting('s.begin')::jsonb->>'createAllowed','true','the first exact begin-create may create');
select is((pg_temp.lifecycle('begin_create',jsonb_build_object(
  'attemptId',current_setting('s.attempt')::uuid,
  'planGeneration',(current_setting('s.plan')::jsonb->>'targetGeneration')::bigint,
  'holderId',current_setting('s.holder')::uuid,'leaseToken',current_setting('s.lease')))->>'createAllowed'),
  'false','begin-create replay never creates a replacement room');
select is((pg_temp.lifecycle('plan')->>'state'),'unknown','restart observes recovery-needed state');
select is(pg_temp.err(format('select atum.company_conversation_room_reset_unknown_create_v12(%L,%L,%L,true)',
  current_setting('s.company'),current_setting('s.conversation'),current_setting('s.attempt'))),
  'P0001/matrix_denied/','an unknown create cannot be reset inside the grace period');
update atum_private.company_conversation_rooms set updated_at=clock_timestamp()-interval '11 minutes'
  where company=current_setting('s.company')::uuid and conversation=current_setting('s.conversation')::uuid;
select is(pg_temp.err(format('select atum.company_conversation_room_reset_unknown_create_v12(%L,%L,%L,false)',
  current_setting('s.company'),current_setting('s.conversation'),current_setting('s.attempt'))),
  'P0001/matrix_denied/','the operator must affirm that exact metadata found no room');
select set_config('s.reset',atum.company_conversation_room_reset_unknown_create_v12(
  current_setting('s.company')::uuid,current_setting('s.conversation')::uuid,
  current_setting('s.attempt')::uuid,true)::text,true);
select isnt(current_setting('s.reset')::jsonb->>'attemptId',current_setting('s.attempt'),
  'a proven-absent unknown create receives a fresh attempt id');
select is(current_setting('s.reset')::jsonb->>'state','new','the reset re-arms creation');
select is(pg_temp.err(format('select pg_temp.lifecycle(%L,%L)', 'begin_create',jsonb_build_object(
  'attemptId',current_setting('s.attempt')::uuid,
  'planGeneration',(current_setting('s.plan')::jsonb->>'targetGeneration')::bigint,
  'holderId',current_setting('s.holder')::uuid,'leaseToken',current_setting('s.lease')))),
  'PT409/stale_plan/','the abandoned attempt can never create after re-arm');
select set_config('s.attempt',current_setting('s.reset')::jsonb->>'attemptId',true);
select is((pg_temp.lifecycle('begin_create',jsonb_build_object(
  'attemptId',current_setting('s.attempt')::uuid,
  'planGeneration',(current_setting('s.plan')::jsonb->>'targetGeneration')::bigint,
  'holderId',current_setting('s.holder')::uuid,'leaseToken',current_setting('s.lease')))->>'createAllowed'),
  'true','the fresh attempt may issue exactly one Matrix create');
select is(pg_temp.err(format('select pg_temp.lifecycle(%L,%L)', 'bind',jsonb_build_object(
  'attemptId',gen_random_uuid(),'planGeneration',(current_setting('s.plan')::jsonb->>'targetGeneration')::bigint,
  'holderId',current_setting('s.holder')::uuid,'leaseToken',current_setting('s.lease'),
  'roomId','!dm:conversation-lifecycle.test','roomDigest',repeat('f',64)))),
  'PT409/stale_plan/','a different attempt cannot bind a recovered room');
select set_config('s.bound',pg_temp.lifecycle('bind',jsonb_build_object(
  'attemptId',current_setting('s.attempt')::uuid,
  'planGeneration',(current_setting('s.plan')::jsonb->>'targetGeneration')::bigint,
  'holderId',current_setting('s.holder')::uuid,'leaseToken',current_setting('s.lease'),
  'roomId','!dm:conversation-lifecycle.test','roomDigest',repeat('f',64)))::text,true);
select is(current_setting('s.bound')::jsonb->>'state','bound','exact metadata recovery binds the room');
select is(current_setting('s.bound')::jsonb->>'roomDigest',repeat('f',64),'the immutable room digest is retained');
select is((pg_temp.lifecycle('bind',jsonb_build_object(
  'attemptId',current_setting('s.attempt')::uuid,
  'planGeneration',(current_setting('s.plan')::jsonb->>'targetGeneration')::bigint,
  'holderId',current_setting('s.holder')::uuid,'leaseToken',current_setting('s.lease'),
  'roomId','!dm:conversation-lifecycle.test','roomDigest',repeat('f',64)))->>'roomId'),
  '!dm:conversation-lifecycle.test','an exact bind replay is idempotent');
select is((atum.company_conversation_read_v15(current_setting('s.owner')::uuid,'read',
  current_setting('s.company')::uuid,current_setting('s.conversation')::uuid)#>>'{conversation,room,state}'),
  'reconciling','a bound conversation is not ready before its first exact reconcile witness');
select is((atum.company_conversation_read_v15(current_setting('s.owner')::uuid,'read',
  current_setting('s.company')::uuid,current_setting('s.conversation')::uuid)#>>'{conversation,room,roomId}'),
  null,'a pre-witness binding is not exposed to the client');
select is(pg_temp.err(format('select pg_temp.lifecycle(%L,%L)', 'bind',jsonb_build_object(
  'attemptId',current_setting('s.attempt')::uuid,
  'planGeneration',(current_setting('s.plan')::jsonb->>'targetGeneration')::bigint,
  'holderId',current_setting('s.holder')::uuid,'leaseToken',current_setting('s.lease'),
  'roomId','!other:conversation-lifecycle.test','roomDigest',repeat('a',64)))),
  'PT409/matrix_request_conflict/','a bound attempt cannot move to another room or digest');
select is((pg_temp.reconcile()->>'state'),'complete','the exact target reconciliation is acknowledged');
select is((pg_temp.lifecycle('plan')->>'state'),'ready','reconciled binding projects ready');
select is((atum.company_conversation_read_v15(current_setting('s.owner')::uuid,'read',
  current_setting('s.company')::uuid,current_setting('s.conversation')::uuid)#>>'{conversation,room,state}'),
  'ready','the client projection becomes ready after the first exact reconcile witness');
select is(jsonb_array_length(atum.company_conversation_room_work_v12(current_setting('s.controller')::uuid,
  repeat('d',64),null,null)->'items'),0,'ready exact binding leaves the work queue');

-- Expand creates a distinct group target and the controller discovers it.
select set_config('s.expanded',(atum.company_conversation_command_v15(current_setting('s.owner')::uuid,'expand',
  current_setting('s.company')::uuid,current_setting('s.conversation')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'participantMemberRefs',jsonb_build_array(
    current_setting('s.owner_ref'),current_setting('s.member_ref'),
    atum_private.company_member_ref(current_setting('s.company')::uuid,current_setting('s.outsider')::uuid)))))::text,true);
select set_config('s.group',(current_setting('s.expanded')::jsonb#>>'{conversation,id}'),true);
select ok(exists(select 1 from jsonb_array_elements(atum.company_conversation_room_work_v12(
  current_setting('s.controller')::uuid,repeat('d',64),null,null)->'items') item
  where item#>>'{target,conversationId}'=current_setting('s.group')),
  'an expanded group conversation enters the work scan');
select set_config('s.conversation',current_setting('s.group'),true);
select set_config('s.target',jsonb_build_object('kind','conversation','conversationId',current_setting('s.group')::uuid,
  'conversationKind','group_dm','participantSetDigest',current_setting('s.expanded')::jsonb#>>'{conversation,participantSetDigest}')::text,true);
select set_config('s.plan',pg_temp.lifecycle('plan')::text,true);
select set_config('s.attempt',current_setting('s.plan')::jsonb->>'attemptId',true);
select lives_ok(format('select pg_temp.lifecycle(%L,%L)','begin_create',jsonb_build_object(
  'attemptId',current_setting('s.attempt')::uuid,'planGeneration',(current_setting('s.plan')::jsonb->>'targetGeneration')::bigint,
  'holderId',current_setting('s.holder')::uuid,'leaseToken',current_setting('s.lease'))),'group create begins');
select lives_ok(format('select pg_temp.lifecycle(%L,%L)','bind',jsonb_build_object(
  'attemptId',current_setting('s.attempt')::uuid,'planGeneration',(current_setting('s.plan')::jsonb->>'targetGeneration')::bigint,
  'holderId',current_setting('s.holder')::uuid,'leaseToken',current_setting('s.lease'),
  'roomId','!group:conversation-lifecycle.test','roomDigest',repeat('a',64))),'group room binds');
select lives_ok('select pg_temp.reconcile()','group room receives its first exact witness');

-- A participant in the bound group remains revoking until that room records
-- the ban. No ordinary channel room is needed to expose this gate.
select set_config('s.outsider_ref',atum_private.company_member_ref(current_setting('s.company')::uuid,
  current_setting('s.outsider')::uuid),true);
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),
  'remove-member',current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),
    'memberRef',current_setting('s.outsider_ref'))),'group participant removal starts');
select is((select state from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.outsider')::uuid),'revoking',
  'a bound conversation prevents the removal fast path');
select is(pg_temp.err(format('select atum.company_member_removal_complete(%L,%L,%L,%L)',
  current_setting('s.controller'),repeat('d',64),current_setting('s.company'),current_setting('s.outsider'))),
  'P0001/matrix_denied/','removal cannot complete before the conversation ban witness');
select ok(exists(select 1 from atum_private.company_member_removal_conversations
  where company=current_setting('s.company')::uuid and member=current_setting('s.outsider')::uuid
    and conversation=current_setting('s.group')::uuid and banned_at is null),
  'the pending conversation witness is durable');
select lives_ok('select pg_temp.reconcile()','the group reconciliation records the removed participant ban');
select is((select state from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.outsider')::uuid),'removed',
  'the conversation witness completes removal');
select ok((select banned_at is not null from atum_private.company_member_removal_conversations
  where company=current_setting('s.company')::uuid and member=current_setting('s.outsider')::uuid
    and conversation=current_setting('s.group')::uuid),
  'the exact group-room ban witness is retained');

-- A read-only target remains due until its read-only policy is witnessed.
update atum_private.company_conversations set state='read_only',generation=generation+1
  where company=current_setting('s.company')::uuid and id=current_setting('s.group')::uuid;
select ok(exists(select 1 from jsonb_array_elements(atum.company_conversation_room_work_v12(
  current_setting('s.controller')::uuid,repeat('d',64),null,null)->'items') item
  where item#>>'{target,conversationId}'=current_setting('s.group')),
  'a read-only conversation remains in the work scan');
select is((atum.company_room_target_plan_v12(current_setting('s.controller')::uuid,repeat('d',64),
  current_setting('s.company')::uuid,current_setting('s.target')::jsonb,1)#>>'{metadata,posting}'),
  'participant_read_only','the due target carries the read-only posting policy');
select lives_ok('select pg_temp.reconcile()','the read-only witness converges');

-- Removal completion advances company authority. Re-witness the unaffected DM
-- before isolating the cursor fixture to its 101 deliberately due rows.
select set_config('s.conversation',current_setting('s.dm'),true);
select set_config('s.target',jsonb_build_object('kind','conversation','conversationId',current_setting('s.dm')::uuid,
  'conversationKind','dm','participantSetDigest',current_setting('s.dm_digest'))::text,true);
select lives_ok('select pg_temp.reconcile()','the unaffected DM carries the completed-removal authority generation');

-- Cursor paging is lexicographic and complete beyond one full 100-row page.
select set_config('s.company_two',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Conversation cursor overflow'))#>>'{company,id}'),true);
do $bulk$
begin
  for i in 1..101 loop
    insert into atum_private.company_conversations(id,company,kind,state,participant_digest,created_by)
      values(('28600000-0000-4000-8000-'||lpad(i::text,12,'0'))::uuid,
        case when i<=49 then current_setting('s.company')::uuid else current_setting('s.company_two')::uuid end,
        'dm','provisioning',encode(extensions.digest(convert_to('cursor-'||i::text,'UTF8'),'sha256'),'hex'),
        current_setting('s.owner')::uuid);
    insert into atum_private.company_conversation_rooms(company,conversation)
      values(case when i<=49 then current_setting('s.company')::uuid else current_setting('s.company_two')::uuid end,
        ('28600000-0000-4000-8000-'||lpad(i::text,12,'0'))::uuid);
  end loop;
end $bulk$;
select set_config('s.page1',atum.company_conversation_room_work_v12(current_setting('s.controller')::uuid,
  repeat('d',64),null,null)::text,true);
select is(jsonb_array_length(current_setting('s.page1')::jsonb->'items'),100,
  'the first work page is bounded to 100 rows');
select ok(current_setting('s.page1')::jsonb->'nextCursor' is not null,
  'a full work page returns a cursor');
select set_config('s.page2',atum.company_conversation_room_work_v12(current_setting('s.controller')::uuid,
  repeat('d',64),(current_setting('s.page1')::jsonb#>>'{nextCursor,companyId}')::uuid,
  (current_setting('s.page1')::jsonb#>>'{nextCursor,conversationId}')::uuid)::text,true);
select is(jsonb_array_length(current_setting('s.page2')::jsonb->'items'),1,
  'the cursor pages past 100 rows without skipping the tail');
select is(current_setting('s.page2')::jsonb->>'nextCursor',null,
  'the final cursor page terminates');

select * from finish();
rollback;
