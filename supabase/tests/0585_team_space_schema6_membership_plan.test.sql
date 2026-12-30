begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.ack(p_controller uuid,p_company uuid,p_plan jsonb,p_holder uuid,p_lease text)
returns jsonb language sql as $$
  select atum.company_room_target_reconciled_v15(p_controller,repeat('c',64),p_company,p_plan->'target',
    jsonb_build_object('schemaVersion',6,'companyId',p_company,'target',p_plan->'target',
      'planGeneration',p_plan->'planGeneration',
      'invitedMemberRefs',(select coalesce(jsonb_agg(e->>'memberRef' order by e->>'memberRef'),'[]')
        from jsonb_array_elements(p_plan->'desiredRecipients') e),
      'bannedMemberRefs','[]'::jsonb,
      'witnessedPossibleGrantUserIds',(select coalesce(jsonb_agg(e->>'userId' order by e->>'userId'),'[]')
        from jsonb_array_elements(p_plan->'possibleGrants') e),
      'metadataRevision',p_plan#>'{metadata,metadataRevision}',
      'avatarRevision',p_plan#>'{metadata,avatarRevision}',
      'roomMentionUserIds',p_plan->'roomMentionUserIds','announcement',p_plan->'announcement',
      'postingUserIds',p_plan->'postingUserIds','policyWitness',repeat('a',64),
      'fence',jsonb_build_object('assignmentEpoch',1,'holderId',p_holder,'leaseToken',p_lease)));
$$;

select atum.matrix_resolve_principal('https://schema6.test','OWNER')->>'principal' owner,
  atum.matrix_resolve_principal('https://schema6.test','MEMBER')->>'principal' member,
  atum.matrix_resolve_principal('https://schema6.test','OTHER')->>'principal' outsider
\gset
insert into atum_private.company_creation_allowlist(principal,note)
  values (:'owner','schema 6'),(:'outsider','schema 6');
insert into atum_private.aliases(handle,state,principal,generation,policy_version)
  values ('schema6_member','assigned',:'member',1,1);
select atum.matrix_human_user_record(:'owner','https://schema6.test','OWNER','@owner:schema6.test'),
  atum.matrix_human_user_record(:'member','https://schema6.test','MEMBER','@member:schema6.test');
select atum.company_workspace_command_v11(:'owner','create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Schema Six'))#>>'{company,id}' company,
  atum.company_workspace_command_v11(:'outsider','create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Other Tenant'))#>>'{company,id}' other_company
\gset
select atum.company_admin_command(:'owner','invitation-create',:'company',null,
  jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','schema6_member','role','member'))#>>'{invitation,id}' invitation
\gset
select atum.company_admin_command(:'member','invitation-accept',:'company',:'invitation',
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept'));
select atum.company_channel_command_v14(:'owner',:'company',null,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','create','displayName','Schema Six','visibility','public'))->>'channelId' channel,
  gen_random_uuid() controller,gen_random_uuid() foreign_controller,gen_random_uuid() holder
\gset
select id as unbound from atum_private.company_channels where company=:'company' and system_key='default'
\gset
insert into atum_private.cloud_controllers(id) values(:'controller'),(:'foreign_controller');
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(:'controller',repeat('c',64)),(:'foreign_controller',repeat('f',64));
update atum_private.company_ai_identity_jobs set controller=:'controller' where company=:'company';
select atum.company_ai_identity_bound(:'controller',repeat('c',64),company,agent,executor,
  'https://schema6.test','SCHEMA6COS','@cos:schema6.test')
  from atum_private.company_ai_identity_jobs where company=:'company';

select atum.company_channel_manager_assign(:'controller',repeat('c',64),'https://schema6.test','SCHEMA6MANAGER','@manager:schema6.test');
select atum.company_channel_manager_controller(:'controller',repeat('c',64),
  (select executor from atum_private.company_channel_manager where singleton),
  jsonb_build_object('operation','lease-acquire','holderId',:'holder'::uuid,'assignmentEpoch',1))->>'leaseToken' lease
\gset
update atum_private.company_channel_manager set session_state='active',session_id='SCHEMA6SESSION',
  session_expires=clock_timestamp()+interval '30 minutes',trust='active' where singleton;
update atum_private.company_channels set state='active' where id=:'channel';
update atum_private.company_channel_rooms set create_attempted=true,room='!six:schema6.test',room_digest=repeat('a',64)
  where company=:'company' and channel=:'channel';
select atum.company_channel_command_v14(:'member',:'company',:'channel',jsonb_build_object(
  'requestId',gen_random_uuid(),'operation','join','expectedChannelGeneration',
  (select generation from atum_private.company_channels where id=:'channel')));
select jsonb_build_object('kind','channel','channelId',:'channel') target,
  atum_private.company_member_ref(:'company',:'member') member_ref
\gset
select atum.team_space_channel_moderation(:'owner',:'company',:'channel',jsonb_build_object(
  'requestId',gen_random_uuid(),'announcement',true,'postMemberRefs','[]'::jsonb,
  'expectedChannelGeneration',(select generation from atum_private.company_channels where id=:'channel')));
select is(pg_temp.ack(:'controller',:'company',
  atum.company_room_target_plan_v15(:'controller',repeat('c',64),:'company',:'target',1),:'holder',:'lease')->>'state',
  'complete','schema 6 setup reconciles before a moderation grant');
select is(atum_private.company_project_reader_ready_room(:'company',:'channel'),'!six:schema6.test',
  'the existing reader readiness check starts current');
select atum.company_ai_membership_plan(:'controller',repeat('c',64),:'company',:'channel',:'holder',:'lease',1) prior
\gset
select atum.team_space_channel_moderation(:'owner',:'company',:'channel',jsonb_build_object(
  'requestId',gen_random_uuid(),'announcement',true,'postMemberRefs',jsonb_build_array(:'member_ref'),
  'expectedChannelGeneration',:'prior'::jsonb->'channelGeneration')) grant_result
\gset
select cmp_ok((:'grant_result'::jsonb->>'channelGeneration')::bigint,'>',(:'prior'::jsonb->>'channelGeneration')::bigint,
  'a new human posting grant advances the channel generation');
select is(atum_private.company_project_reader_ready_room(:'company',:'channel'),null,
  'the existing reader readiness check still refuses the previous human reconciliation');

select throws_ok(format('select atum.company_ai_membership_plan(%L,%L,%L,%L,%L,%L,1)',
  :'controller',repeat('c',64),:'company',:'channel',:'holder',repeat('z',64)),
  'P0001','matrix_denied','a wrong lease cannot read desired service authority');
select throws_ok(format('select atum.company_ai_membership_plan(%L,%L,%L,%L,%L,%L,1)',
  :'foreign_controller',repeat('f',64),:'company',:'channel',:'holder',:'lease'),
  'P0001','matrix_denied','another authenticated controller cannot borrow the manager term');
select throws_ok(format('select atum.company_ai_membership_plan(%L,%L,%L,%L,%L,%L,2)',
  :'controller',repeat('c',64),:'company',:'channel',:'holder',:'lease'),
  'P0001','matrix_denied','the manager epoch must match the lease');
select throws_ok(format('select atum.company_ai_membership_plan(%L,%L,%L,%L,%L,%L,1)',
  :'controller',repeat('c',64),:'company',:'channel',gen_random_uuid(),:'lease'),
  'P0001','matrix_denied','the manager holder must match the lease');
savepoint expired_term;
update atum_private.company_channel_manager set lease_acquired=now()-interval '2 minutes',
  lease_expires=now()-interval '1 minute' where singleton;
select throws_ok(format('select atum.company_ai_membership_plan(%L,%L,%L,%L,%L,%L,1)',
  :'controller',repeat('c',64),:'company',:'channel',:'holder',:'lease'),
  'P0001','matrix_denied','an expired lease cannot read the roster');
rollback to savepoint expired_term;
select throws_ok(format('select atum.company_ai_membership_plan(%L,%L,%L,%L,%L,%L,1)',
  :'controller',repeat('c',64),:'other_company',:'channel',:'holder',:'lease'),
  'PT404','matrix_not_found','a channel cannot be resolved under a different company');
select throws_ok(format('select atum.company_ai_membership_plan(%L,%L,%L,%L,%L,%L,1)',
  :'controller',repeat('c',64),:'company',:'unbound',:'holder',:'lease'),
  'PT503','matrix_unavailable','an unbound room has no scoped service plan');
select ok(has_function_privilege('service_role','atum.company_ai_membership_plan(uuid,text,uuid,uuid,uuid,text,bigint)','execute')
  and not has_function_privilege('authenticated','atum.company_ai_membership_plan(uuid,text,uuid,uuid,uuid,text,bigint)','execute')
  and not has_function_privilege('anon','atum.company_ai_membership_plan(uuid,text,uuid,uuid,uuid,text,bigint)','execute'),
  'the scoped RPC is callable only through the service role');

select updated_at as before_read from atum_private.company_ai_channel_memberships
  where company=:'company' and channel=:'channel'
\gset
select atum.company_ai_membership_plan(:'controller',repeat('c',64),:'company',:'channel',:'holder',:'lease',1) services,
  atum.company_room_target_plan_v15(:'controller',repeat('c',64),:'company',:'target',1) humans
\gset
select is(:'services'::jsonb->'channelGeneration',:'humans'::jsonb->'targetGeneration',
  'the desired roster is available at the bumped generation before the human ack');
select is(:'services'::jsonb->'companyGeneration',:'humans'::jsonb->'companyGeneration',
  'the two plans agree on current company authority');
select is(:'services'::jsonb->>'roomId','!six:schema6.test','the desired roster identifies the bound Matrix room');
select is(:'services'::jsonb#>>'{desiredServiceUsers,0,userId}','@cos:schema6.test',
  'the service binding grants the active CoS before Matrix observes a join');
select is((select updated_at from atum_private.company_ai_channel_memberships where company=:'company' and channel=:'channel'),
  :'before_read'::timestamptz,'the scoped GET performs no membership write');
select is(:'humans'::jsonb->'postingUserIds','["@member:schema6.test","@owner:schema6.test"]'::jsonb,
  'the apply input includes the newly granted human and the moderator');
-- The harness exercises the real SQL acknowledgement using the Matrix apply witness supplied by the controller.
select is(pg_temp.ack(:'controller',:'company',:'humans',:'holder',:'lease')->>'state','complete',
  'the same schema 6 plan acknowledges the applied grant');
select is(atum_private.company_project_reader_ready_room(:'company',:'channel'),'!six:schema6.test',
  'the human receipt makes the reader room ready again');
select is(atum_private.company_ai_membership_plan(:'controller',repeat('c',64),:'company',:'channel')->>'combinedScopeDigest',
  :'services'::jsonb->>'combinedScopeDigest','the moderation-only plan digest matches the legacy service receipt after human ack');
select is(atum.company_ai_membership_reconciled(:'controller',repeat('c',64),jsonb_build_object(
  'schemaVersion',1,'operation','reconciled','companyId',:'company','channelId',:'channel',
  'roomId',:'services'::jsonb->'roomId','managerAssignmentEpoch',1,'combinedScopeDigest',:'services'::jsonb->'combinedScopeDigest',
  'policyWitness',repeat('a',64),'observedServiceUsers',jsonb_build_array(
    (:'services'::jsonb#>'{desiredServiceUsers,0}')-'executorId'-'assignmentEpoch'||
    '{"membership":"join","joinEventId":"$cos:schema6.test"}'::jsonb)))->>'recorded','true',
  'the existing service ack accepts observations for the current scope');
select is(atum.company_ai_membership_plan(:'controller',repeat('c',64),:'company',:'channel',:'holder',:'lease',1)->>'needsReconcile',
  'false','the scoped plan converges after the service receipt');

savepoint disabled_cos;
update atum_private.company_ai_agents set enabled=false where company=:'company';
select atum.company_ai_membership_plan(:'controller',repeat('c',64),:'company',:'channel',:'holder',:'lease',1) disabled
\gset
select is(:'disabled'::jsonb->'desiredServiceUsers','[]'::jsonb,'a disabled CoS loses authority despite its prior join');
select is(:'disabled'::jsonb#>>'{excludedServiceUsers,0,userId}','@cos:schema6.test','the disabled binding is explicitly excluded');
rollback to savepoint disabled_cos;

update atum_private.company_channels set state='archived',archived_at=now(),generation=generation+1 where id=:'channel';
select atum.company_ai_membership_plan(:'controller',repeat('c',64),:'company',:'channel',:'holder',:'lease',1) archived
\gset
select is(:'archived'::jsonb->>'roomId','!six:schema6.test','an archived bound room still has a plan before human ack');
select is(:'archived'::jsonb->'desiredServiceUsers','[]'::jsonb,'the prior CoS join grants no archive posting authority');
select is(:'archived'::jsonb#>>'{excludedServiceUsers,0,userId}','@cos:schema6.test','the archived CoS is explicitly excluded');
select is(atum.company_ai_channel_members(:'controller',repeat('c',64),:'company',:'channel')#>>'{serviceUsers,0,membership}',
  'join','the old observations endpoint still reports the prior join');

select * from finish();
rollback;
