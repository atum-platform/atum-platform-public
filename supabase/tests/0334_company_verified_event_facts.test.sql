begin;
create extension if not exists pgtap with schema extensions;
select plan(12);

select ok(not has_table_privilege('service_role','atum_private.human_matrix_users','SELECT')
  and not has_table_privilege('service_role','atum_private.company_channel_admissions','SELECT'),
  'the fact readers are the only path to sender and admission facts');
select is((select count(*)::text from unnest(array[
  'atum.company_ai_verified_facts(uuid,text,uuid,text,text)',
  'atum.company_board_verified_room(uuid,text,uuid,uuid)',
  'atum.company_board_verified_facts(uuid,text,uuid,uuid,text,text,uuid)'
]) f where has_function_privilege('service_role',f,'EXECUTE')),'3',
  'service role receives exactly the three read-only fact readers');
select ok(not has_function_privilege('authenticated',
    'atum.company_ai_verified_facts(uuid,text,uuid,text,text)','EXECUTE')
  and not has_function_privilege('service_role',
    'atum_private.company_verified_sender(uuid,uuid,text)','EXECUTE'),
  'the shared sender proof and API roles stay closed');

select set_config('v.issuer','https://verified-facts.invalid','true');
select set_config('v.owner',atum.matrix_resolve_principal(current_setting('v.issuer'),'OWNER')->>'principal',true);
select set_config('v.member',atum.matrix_resolve_principal(current_setting('v.issuer'),'MEMBER')->>'principal',true);
select set_config('v.tmp',atum.matrix_human_user_record(current_setting('v.owner')::uuid,
  current_setting('v.issuer'),'OWNER','@owner:verified.invalid')::text,true);
select set_config('v.tmp',atum.matrix_human_user_record(current_setting('v.member')::uuid,
  current_setting('v.issuer'),'MEMBER','@member:verified.invalid')::text,true);
select set_config('v.company',(atum.company_workspace_command(current_setting('v.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Verified Facts'))#>>'{company,id}'),true);
select set_config('v.tmp',atum.company_workspace_command(current_setting('v.owner')::uuid,'invite',
  current_setting('v.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('v.member'),'role','member'))::text,true);
select set_config('v.invite',atum.company_workspace_command(current_setting('v.member')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select set_config('v.tmp',atum.company_workspace_command(current_setting('v.member')::uuid,'accept',
  current_setting('v.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('v.invite')))::text,true);
select set_config('v.member_ref',atum_private.company_member_ref(current_setting('v.company')::uuid,
  current_setting('v.member')::uuid),true);
select set_config('v.channel',(select id::text from atum_private.company_channels
  where company=current_setting('v.company')::uuid and system_key='default'),true);
select set_config('v.room','!verified:verified.invalid',true);

select set_config('v.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('v.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('v.controller')::uuid,repeat('c',64));
select set_config('v.tmp',atum.company_channel_manager_assign(current_setting('v.controller')::uuid,
  repeat('c',64),current_setting('v.issuer'),'FACTSMANAGER','@facts-manager:verified.invalid')::text,true);
update atum_private.company_channel_manager set trust='active',session_state='active',
  session_id='FACTSMANAGERSESSION',session_expires=clock_timestamp()+interval '1 hour' where singleton;
update atum_private.company_channels set state='active'
  where company=current_setting('v.company')::uuid and id=current_setting('v.channel')::uuid;
update atum_private.company_channel_rooms room set create_attempted=true,room=current_setting('v.room'),
  room_digest=repeat('a',64),policy_witness=repeat('b',64),
  reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
  reconciled_manager_epoch=1,reconciled_channel_state='active',
  reconciled_members=atum_private.company_channel_expected_members(room.company,room.channel),
  reconciled_exclusions=atum_private.company_channel_expected_exclusions(room.company,room.channel)
  from atum_private.company_workspaces w,atum_private.company_channels ch
  where room.company=current_setting('v.company')::uuid and room.channel=current_setting('v.channel')::uuid
    and w.principal=room.company and ch.company=room.company and ch.id=room.channel;

-- Company creation already reserved exactly one CoS identity job; bind it to
-- this controller and provision the durable rows the Release B provider owns.
select set_config('v.agent',(select agent::text from atum_private.company_ai_identity_jobs
  where company=current_setting('v.company')::uuid),true);
select set_config('v.executor',(select executor::text from atum_private.company_ai_identity_jobs
  where company=current_setting('v.company')::uuid),true);
select set_config('v.device',(select device from atum_private.company_ai_identity_jobs
  where company=current_setting('v.company')::uuid),true);
update atum_private.company_ai_identity_jobs set controller=current_setting('v.controller')::uuid
  where company=current_setting('v.company')::uuid;
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
  values(current_setting('v.company')::uuid,current_setting('v.agent')::uuid,current_setting('v.issuer'),
    'FACTSCO','@facts-cos:verified.invalid');
insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,kind,expires_at)
  values(current_setting('v.executor')::uuid,current_setting('v.company')::uuid,current_setting('v.device'),
    gen_random_uuid(),'active',current_setting('v.agent')::uuid,'company_ai',
    clock_timestamp()+interval '1 hour');
insert into atum_private.company_ai_agents(company,agent,executor,enabled,revision,state,assignment_epoch)
  values(current_setting('v.company')::uuid,current_setting('v.agent')::uuid,
    current_setting('v.executor')::uuid,true,1,'ready',1);
insert into atum_private.cloud_enrollments(id,owner,agent,kind,executor,controller,request_id,request_hash,
  disclosure_version,state,trust)
  values((select enrollment from atum_private.company_ai_identity_jobs
      where company=current_setting('v.company')::uuid),current_setting('v.company')::uuid,
    current_setting('v.agent')::uuid,'company_ai',current_setting('v.executor')::uuid,
    current_setting('v.controller')::uuid,(select request from atum_private.company_ai_identity_jobs
      where company=current_setting('v.company')::uuid),repeat('f',64),1,'active','trusted');

select is(atum.company_ai_verified_facts(current_setting('v.controller')::uuid,repeat('c',64),
    current_setting('v.executor')::uuid,current_setting('v.room'),'@member:verified.invalid')
  #>>'{senderPrincipal}',current_setting('v.member'),
  'the intake reader resolves the sender from the room booking and current admission');
select is(atum.company_ai_verified_facts(current_setting('v.controller')::uuid,repeat('c',64),
    current_setting('v.executor')::uuid,current_setting('v.room'),'@member:verified.invalid')
  #>>'{agentUserId}','@facts-cos:verified.invalid',
  'the intake reader returns the CoS Matrix user, never a controller claim');
select throws_ok(format('select atum.company_ai_verified_facts(%L,%L,%L,%L,%L)',
    current_setting('v.controller'),repeat('c',64),current_setting('v.executor'),
    '!other:verified.invalid','@member:verified.invalid'),'matrix_denied',
  'a room that is not the ready channel binding is refused');
select throws_ok(format('select atum.company_ai_verified_facts(%L,%L,%L,%L,%L)',
    current_setting('v.controller'),repeat('c',64),current_setting('v.executor'),
    current_setting('v.room'),'@stranger:verified.invalid'),'matrix_denied',
  'an unknown sender has no facts');
select throws_ok(format('select atum.company_ai_verified_facts(%L,%L,%L,%L,%L)',
    current_setting('v.controller'),repeat('c',64),current_setting('v.executor'),
    current_setting('v.room'),'@facts-cos:verified.invalid'),'matrix_denied',
  'the CoS cannot intake its own message');

select is(atum.company_board_verified_room(current_setting('v.controller')::uuid,repeat('c',64),
    current_setting('v.company')::uuid,current_setting('v.channel')::uuid)->>'roomId',
  current_setting('v.room'),'the board reader resolves the one ready channel room');
select is(atum.company_board_verified_facts(current_setting('v.controller')::uuid,repeat('c',64),
    current_setting('v.company')::uuid,current_setting('v.channel')::uuid,current_setting('v.room'),
    '@owner:verified.invalid',null)#>>'{memberRef}',atum_private.company_member_ref(
      current_setting('v.company')::uuid,current_setting('v.owner')::uuid),
  'the board reader returns the exact member reference for the verified sender');
select is(atum.company_board_verified_facts(current_setting('v.controller')::uuid,repeat('c',64),
    current_setting('v.company')::uuid,current_setting('v.channel')::uuid,current_setting('v.room'),
    '@owner:verified.invalid',null)->>'senderRole','owner',
  'the board reader derives the company role, not a controller field');
select ok((atum.company_board_verified_facts(current_setting('v.controller')::uuid,repeat('c',64),
    current_setting('v.company')::uuid,current_setting('v.channel')::uuid,current_setting('v.room'),
    '@owner:verified.invalid',null)->>'scopeDigest')~'^[a-f0-9]{64}$',
  'the board publication scope is a platform digest');

select * from finish();
rollback;
