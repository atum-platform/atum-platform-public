-- 0370: Company AI service observation must work before human room readiness.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.reconcile_channel(p_company uuid,p_channel uuid) returns jsonb
language plpgsql as $$
declare v_plan jsonb;v_invited jsonb;v_banned jsonb;v_possible jsonb;
begin
  v_plan:=atum.company_channel_room_plan_v11(current_setting('c370.controller')::uuid,repeat('c',64),
    p_company,p_channel,1);
  select coalesce(jsonb_agg(to_jsonb(e->>'memberRef') order by e->>'memberRef'),'[]'::jsonb)
    into v_invited from jsonb_array_elements(v_plan->'desiredRecipients') e;
  select coalesce(jsonb_agg(to_jsonb(e->>'memberRef') order by e->>'memberRef'),'[]'::jsonb)
    into v_banned from jsonb_array_elements(v_plan->'exclusions') e where e ? 'userId';
  select coalesce(jsonb_agg(to_jsonb(e->>'userId') order by e->>'userId'),'[]'::jsonb)
    into v_possible from jsonb_array_elements(v_plan->'possibleGrants') e;
  return atum.company_channel_room_reconciled_v11(
    current_setting('c370.controller')::uuid,repeat('c',64),p_company,p_channel,
    jsonb_build_object('schemaVersion',2,'companyId',p_company,'channelId',p_channel,
      'planGeneration',(v_plan->>'planGeneration')::bigint,'invitedMemberRefs',v_invited,
      'bannedMemberRefs',v_banned,'witnessedPossibleGrantUserIds',v_possible,
      'metadataRevision',(v_plan#>>'{metadata,metadataRevision}')::bigint,
      'policyWitness',repeat('a',64),'fence',jsonb_build_object('assignmentEpoch',1,
        'holderId',current_setting('c370.holder')::uuid,'leaseToken',current_setting('c370.lease'))));
end $$;

select set_config('c370.issuer','https://bound-room-0370.invalid/'||gen_random_uuid(),true);
select set_config('c370.owner',atum.matrix_resolve_principal(
  current_setting('c370.issuer'),'OWNER')->>'principal',true);
select lives_ok(format('select atum.matrix_human_user_record(%L,%L,%L,%L)',
  current_setting('c370.owner'),current_setting('c370.issuer'),'OWNER','@owner:bound-room-0370.invalid'),
  'the company owner has one Matrix identity');
insert into atum_private.company_creation_allowlist(principal,note)
  values(current_setting('c370.owner')::uuid,'0370 bound-room regression');
select set_config('c370.company',atum.company_workspace_command_v11(
  current_setting('c370.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Bound room 0370'))#>>'{company,id}',true);
select set_config('c370.channel',(select id::text from atum_private.company_channels
  where company=current_setting('c370.company')::uuid and onboarding_role='random'),true);
select set_config('c370.general',(select id::text from atum_private.company_channels
  where company=current_setting('c370.company')::uuid and system_key='default'),true);

select set_config('c370.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('c370.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('c370.controller')::uuid,repeat('c',64));
update atum_private.company_ai_identity_jobs set controller=current_setting('c370.controller')::uuid
  where company=current_setting('c370.company')::uuid;
select set_config('c370.agent',(select agent::text from atum_private.company_ai_identity_jobs
  where company=current_setting('c370.company')::uuid),true);
select set_config('c370.executor',(select executor::text from atum_private.company_ai_identity_jobs
  where company=current_setting('c370.company')::uuid),true);
select lives_ok(format('select atum.company_ai_identity_bound(%L,%L,%L,%L,%L,%L,%L,%L)',
  current_setting('c370.controller'),repeat('c',64),current_setting('c370.company'),
  current_setting('c370.agent'),current_setting('c370.executor'),current_setting('c370.issuer'),
  'BOUNDROOMCOS','@chief-of-staff:bound-room-0370.invalid'),
  'the company CoS identity binds through the current controller');

select lives_ok(format('select atum.company_channel_manager_assign(%L,%L,%L,%L,%L)',
  current_setting('c370.controller'),repeat('c',64),current_setting('c370.issuer'),
  'BOUNDROOMMANAGER','@manager:bound-room-0370.invalid'),
  'the room manager is assigned through the same controller');
select set_config('c370.manager_executor',(select executor::text
  from atum_private.company_channel_manager where singleton),true);
select set_config('c370.holder',gen_random_uuid()::text,true);
select set_config('c370.lease',atum.company_channel_manager_controller(
  current_setting('c370.controller')::uuid,repeat('c',64),current_setting('c370.manager_executor')::uuid,
  jsonb_build_object('operation','lease-acquire','holderId',current_setting('c370.holder')::uuid,
    'assignmentEpoch',1))#>>'{leaseToken}',true);
update atum_private.company_channel_manager set session_state='active',
  session_id='BOUNDROOMMANAGERSESSION',session_expires=clock_timestamp()+interval '30 minutes',trust='active'
  where singleton;

-- Match production: #general is already active and reconciled, so only the new
-- random channel is the bound-but-not-ready membership-work item.
update atum_private.company_channels set state='active'
  where company=current_setting('c370.company')::uuid and id=current_setting('c370.general')::uuid;
update atum_private.company_channel_rooms room set create_attempted=true,
  room='!general:bound-room-0370.invalid',room_digest=repeat('1',64),policy_witness=repeat('2',64),
  reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
  reconciled_manager_epoch=1,reconciled_channel_state='active',
  reconciled_members=array[current_setting('c370.owner')::uuid],reconciled_exclusions='{}'::uuid[]
  from atum_private.company_workspaces w,atum_private.company_channels ch
  where room.company=current_setting('c370.company')::uuid and room.channel=current_setting('c370.general')::uuid
    and w.principal=room.company and ch.company=room.company and ch.id=room.channel;
select set_config('c370.general_plan',atum_private.company_ai_membership_plan(
  current_setting('c370.controller')::uuid,repeat('c',64),current_setting('c370.company')::uuid,
  current_setting('c370.general')::uuid)::text,true);
insert into atum_private.company_ai_service_observations(
  company,channel,principal,kind,user_id,membership,join_event,manager_assignment_epoch,
  combined_scope_digest,room,policy_witness)
values(current_setting('c370.company')::uuid,current_setting('c370.general')::uuid,
  current_setting('c370.agent')::uuid,'company_cos','@chief-of-staff:bound-room-0370.invalid','join',
  '$general:bound-room-0370.invalid',1,current_setting('c370.general_plan')::jsonb->>'combinedScopeDigest',
  '!general:bound-room-0370.invalid',repeat('2',64));

update atum_private.company_channel_rooms set create_attempted=true,
  room='!random:bound-room-0370.invalid',room_digest=repeat('a',64)
  where company=current_setting('c370.company')::uuid and channel=current_setting('c370.channel')::uuid;

select is(atum_private.company_project_reader_ready_room(
  current_setting('c370.company')::uuid,current_setting('c370.channel')::uuid),null,
  'the production-shaped bound room is not human-ready yet');
select is((select desired::text from atum_private.company_ai_channel_memberships
  where company=current_setting('c370.company')::uuid and channel=current_setting('c370.channel')::uuid),
  'false','the provisioning channel keeps CoS membership undesired');
select set_config('c370.bound_plan',atum_private.company_ai_membership_plan(
  current_setting('c370.controller')::uuid,repeat('c',64),current_setting('c370.company')::uuid,
  current_setting('c370.channel')::uuid)::text,true);
select is(current_setting('c370.bound_plan')::jsonb->>'roomId','!random:bound-room-0370.invalid',
  'a controller-bound room produces a service observation plan before readiness');
select is(jsonb_array_length(current_setting('c370.bound_plan')::jsonb->'desiredServiceUsers'),0,
  'the pre-ready plan desires no CoS membership');
select is(current_setting('c370.bound_plan')::jsonb#>>'{excludedServiceUsers,0,kind}','company_cos',
  'the pre-ready plan keeps the provisioning CoS explicitly excluded');
select is((atum.company_ai_membership_work(current_setting('c370.controller')::uuid,repeat('c',64),null)
  #>>'{items,0,roomId}'),'!random:bound-room-0370.invalid',
  'membership work is no longer poisoned by one bound-but-not-ready channel');

insert into atum_private.company_ai_service_observations(
  company,channel,principal,kind,user_id,membership,join_event,manager_assignment_epoch,
  combined_scope_digest,room,policy_witness)
values(current_setting('c370.company')::uuid,current_setting('c370.channel')::uuid,
  current_setting('c370.agent')::uuid,'company_cos','@chief-of-staff:bound-room-0370.invalid','join',
  '$cos:bound-room-0370.invalid',1,current_setting('c370.bound_plan')::jsonb->>'combinedScopeDigest',
  '!random:bound-room-0370.invalid',repeat('b',64));
select is((atum.company_ai_channel_members(current_setting('c370.controller')::uuid,repeat('c',64),
  current_setting('c370.company')::uuid,current_setting('c370.channel')::uuid)
  #>>'{serviceUsers,0,membership}'),'join',
  'channel-members exposes a live CoS so the human pass can preserve it');

select set_config('c370.foreign',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('c370.foreign')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('c370.foreign')::uuid,repeat('f',64));
select throws_ok(format('select atum.company_ai_channel_members(%L,%L,%L,%L)',
  current_setting('c370.foreign'),repeat('f',64),current_setting('c370.company'),current_setting('c370.channel')),
  'P0001','matrix_denied','a credentialed foreign controller still fails the manager fence');
select set_config('c370.unbound',gen_random_uuid()::text,true);
insert into atum_private.company_channels(id,company,display_name,state,created_by)
values(current_setting('c370.unbound')::uuid,current_setting('c370.company')::uuid,
  'Unbound 0370','provisioning',current_setting('c370.owner')::uuid);
select throws_ok(format('select atum.company_ai_channel_members(%L,%L,%L,%L)',
  current_setting('c370.controller'),repeat('c',64),current_setting('c370.company'),current_setting('c370.unbound')),
  'PT503','matrix_unavailable','a channel without a bound Matrix room still fails closed');

select is(pg_temp.reconcile_channel(current_setting('c370.company')::uuid,
  current_setting('c370.channel')::uuid)->>'state','complete',
  'the fenced human room pass completes from the bound observation state');
select is((select state from atum_private.company_channels where company=current_setting('c370.company')::uuid
  and id=current_setting('c370.channel')::uuid),'active','the human pass activates the provisioning channel');
select is((select desired::text from atum_private.company_ai_channel_memberships
  where company=current_setting('c370.company')::uuid and channel=current_setting('c370.channel')::uuid),
  'true','the existing channel-sync trigger desires the CoS after activation');

select set_config('c370.active_plan',atum_private.company_ai_membership_plan(
  current_setting('c370.controller')::uuid,repeat('c',64),current_setting('c370.company')::uuid,
  current_setting('c370.channel')::uuid)::text,true);
select is(current_setting('c370.active_plan')::jsonb#>>'{desiredServiceUsers,0,kind}','company_cos',
  'the active plan moves the same CoS into the desired service roster');
select is(atum.company_ai_membership_reconciled(current_setting('c370.controller')::uuid,repeat('c',64),
  jsonb_build_object('schemaVersion',1,'operation','reconciled','companyId',current_setting('c370.company'),
    'channelId',current_setting('c370.channel'),'roomId','!random:bound-room-0370.invalid',
    'managerAssignmentEpoch',1,'combinedScopeDigest',current_setting('c370.active_plan')::jsonb->>'combinedScopeDigest',
    'policyWitness',repeat('c',64),'observedServiceUsers',jsonb_build_array(jsonb_build_object(
      'kind','company_cos','principal',current_setting('c370.agent'),
      'userId','@chief-of-staff:bound-room-0370.invalid','membership','join',
      'joinEventId','$cos:bound-room-0370.invalid'))))->>'recorded','true',
  'the ordinary service-membership acknowledgement records after activation');
select is(atum_private.company_ai_membership_plan(current_setting('c370.controller')::uuid,repeat('c',64),
  current_setting('c370.company')::uuid,current_setting('c370.channel')::uuid)->>'needsReconcile','false',
  'the provisioning-to-active retry converges without dropping the live CoS');

select * from finish();
rollback;
