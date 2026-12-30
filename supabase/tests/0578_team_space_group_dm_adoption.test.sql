begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'no error';
exception when others then
  return sqlstate||'/'||sqlerrm;
end $$;

select atum.matrix_resolve_principal('https://w1-authority.test','owner')->>'principal' as owner,
  atum.matrix_resolve_principal('https://w1-authority.test','admin')->>'principal' as admin,
  atum.matrix_resolve_principal('https://w1-authority.test','creator')->>'principal' as creator,
  atum.matrix_resolve_principal('https://w1-authority.test','phone')->>'principal' as phone,
  atum.matrix_resolve_principal('https://w1-authority.test','outsider')->>'principal' as outsider
\gset
insert into atum_private.company_creation_allowlist(principal,note)
values (:'owner','wave 1'),(:'outsider','wave 1');
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('wone_admin','assigned',:'admin',1,1),
  ('wone_creator','assigned',:'creator',1,1),
  ('wone_phone','assigned',:'phone',1,1);

select atum.company_workspace_command_v11(:'owner','create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Wave One'))#>>'{company,id}' as company,
  atum.company_workspace_command_v11(:'outsider','create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Other Tenant'))#>>'{company,id}' as other
\gset

create function pg_temp.invite(p_inviter uuid,p_company uuid,p_handle text,p_role text) returns uuid
language sql as $$
  select (atum.company_admin_command(p_inviter,'invitation-create',p_company,null,
    jsonb_build_object('requestId',gen_random_uuid(),'memberHandle',p_handle,'role',p_role))#>>'{invitation,id}')::uuid
$$;
select pg_temp.invite(:'owner',:'company','wone_admin','admin') as admin_inv,
  pg_temp.invite(:'owner',:'company','wone_creator','member') as creator_inv,
  pg_temp.invite(:'owner',:'company','wone_phone','member') as phone_inv,
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept') as accept_body
\gset
select atum.company_admin_command(:'admin','invitation-accept',:'company',:'admin_inv',:'accept_body');
select atum.company_admin_command(:'creator','invitation-accept',:'company',:'creator_inv',
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept'));
select gen_random_uuid() as phone_accept_id \gset
select atum.company_admin_command(:'phone','invitation-accept',:'company',:'phone_inv',
  jsonb_build_object('requestId',:'phone_accept_id','action','accept'));
select is(atum.company_admin_command(:'phone','invitation-accept',:'company',:'phone_inv',
  jsonb_build_object('requestId',:'phone_accept_id','action','accept'))->>'replayed','true',
  'same request ID can retry company invitation acceptance');
select is(pg_temp.err(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',:'phone','invitation-accept',
  :'company',:'phone_inv',jsonb_build_object('requestId',gen_random_uuid(),'action','accept'))),
  'PT409/invitation_terminal','a second acceptance ID does not admit twice');


select atum.matrix_resolve_principal('https://w1-authority.test','observer')->>'principal' as observer
\gset
insert into atum_private.aliases(handle,state,principal,generation,policy_version)
  values ('wone_observer','assigned',:'observer',1,1);
select atum.company_admin_command(:'observer','invitation-accept',:'company',
  pg_temp.invite(:'owner',:'company','wone_observer','member'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept'));
select atum_private.company_member_ref(:'company',:'owner') as owner_ref,
  atum_private.company_member_ref(:'company',:'admin') as admin_ref,
  atum_private.company_member_ref(:'company',:'creator') as creator_ref,
  atum_private.company_member_ref(:'company',:'phone') as phone_ref,
  atum_private.company_member_ref(:'other',:'outsider') as other_ref,
  gen_random_uuid() as controller
\gset
insert into atum_private.cloud_controllers(id) values (:'controller');
insert into atum_private.cloud_controller_credentials(controller,digest)
  values (:'controller',repeat('a',64));
select atum.company_channel_manager_assign(:'controller',repeat('a',64),'https://w1-authority.test',
  'GROUPDM','@manager:w1.test');

select jsonb_build_object('requestId',gen_random_uuid(),'participantMemberRefs',
  jsonb_build_array(:'owner_ref',:'admin_ref',:'creator_ref')) as open_body
\gset
select atum.company_conversation_command_v15(:'owner','open',:'company',null,:'open_body') as opened
\gset
select :'opened'::jsonb#>>'{conversation,id}' as group_id,
  :'opened'::jsonb#>>'{conversation,participantSetDigest}' as group_digest,
  jsonb_build_object('requestId',gen_random_uuid(),'expectedConversationGeneration',1,
    'displayName','Converted Room','memberRef',:'phone_ref') as convert_body
\gset
select is(pg_temp.err(format('select atum.company_group_dm_convert(%L,%L,%L,%L)',
    :'phone',:'company',:'group_id',:'convert_body')),
  'P0001/conversation_unavailable','same-company nonmember cannot convert');
select is(pg_temp.err(format('select atum.company_group_dm_convert(%L,%L,%L,%L)',
    :'owner',:'company',:'group_id',:'convert_body')),
  'PT409/conversation_read_only','a provisioning group cannot convert');
select is(pg_temp.err(format('select atum.company_group_dm_convert(%L,%L,%L,%L)',
    :'outsider',:'other',:'group_id',:'convert_body')),
  'P0001/conversation_unavailable','a different company cannot convert the group');

-- Simulate the exact bound/reconciled room witness from the controller.
update atum_private.company_conversations set state='active' where id=:'group_id';
update atum_private.company_conversation_rooms
  set room='!original:w1.test',room_digest=repeat('b',64),create_state='bound',policy_witness=repeat('c',64),
    reconciled_state='active',reconciled_generation=1,
    reconciled_authority_generation=(select generation from atum_private.company_workspaces where principal=:'company'),
    reconciled_manager_epoch=1,
    reconciled_members=(select array_agg(member order by member) from atum_private.company_conversation_participants
      where company=:'company' and conversation=:'group_id')
  where company=:'company' and conversation=:'group_id';
select is(pg_temp.err(format('select atum.company_group_dm_convert(%L,%L,%L,%L)',
    :'owner',:'company',:'group_id',jsonb_set(:'convert_body','{memberRef}',to_jsonb(:'other_ref'::text)))),
  'P0001/participant_unavailable','a foreign-company member reference cannot expand the audience');
select is(pg_temp.err(format('select atum.company_group_dm_convert(%L,%L,%L,%L)',
    :'creator',:'company',:'group_id',jsonb_set(:'convert_body','{expectedConversationGeneration}','2'))),
  'PT409/participant_set_conflict','a stale conversion cannot move the room');

create function pg_temp.try_convert(p_actor uuid,p_company uuid,p_group uuid,p_body jsonb)
returns text language sql as $$
  select pg_temp.err(format('select atum.company_group_dm_convert(%L,%L,%L,%L)',
    p_actor,p_company,p_group,p_body))
$$;
update atum_private.company_workspaces set channel_creation_policy='admins_only' where principal=:'company';
select is(pg_temp.try_convert(:'creator',:'company',:'group_id',:'convert_body'),
  'P0001/channel_creation_restricted','a participant who is a member cannot convert in an admins-only company');
update atum_private.company_workspaces set channel_creation_policy='members' where principal=:'company';
select is(pg_temp.try_convert(:'creator',:'company',:'group_id',
    jsonb_set(:'convert_body','{memberRef}',to_jsonb(:'admin_ref'::text))),
  'P0001/participant_unavailable','cannot add someone already in the group');
update atum.principals set state='suspended' where id=:'phone';
select is(pg_temp.try_convert(:'creator',:'company',:'group_id',:'convert_body'),
  'P0001/participant_unavailable','an active company seat does not make a suspended principal eligible');
update atum.principals set state='active',kind='agent' where id=:'phone';
select is(pg_temp.try_convert(:'creator',:'company',:'group_id',:'convert_body'),
  'P0001/participant_unavailable','an agent with a company seat and ref cannot be added');
update atum.principals set kind='human' where id=:'phone';
update atum_private.company_conversations set state='read_only' where id=:'group_id';
select is(pg_temp.try_convert(:'creator',:'company',:'group_id',:'convert_body'),
  'PT409/conversation_read_only','a previously reconciled source made read-only cannot convert');
update atum_private.company_conversations set state='active' where id=:'group_id';
-- Simulate a damaged legacy group, retaining its exact stored room witness.
delete from atum_private.company_conversation_participants where conversation=:'group_id' and member=:'admin';
select is(pg_temp.try_convert(:'creator',:'company',:'group_id',:'convert_body'),
  'PT409/participant_limit','a group source with fewer than three participants is refused');
insert into atum_private.company_conversation_participants(company,conversation,member,admission_epoch)
  select company,:'group_id',member,admission_epoch from atum_private.company_memberships
  where company=:'company' and member=:'admin';

\if :{?native_conversion_race}
-- Publish only the fixture to the two real backends in the disposable native harness.
create extension if not exists dblink with schema extensions;
commit;
begin;
set local search_path=public,extensions;
select format('host=127.0.0.1 port=%s dbname=%L user=%L options=%L',
  inet_server_port(),current_database(),current_user,'-c statement_timeout=15000') as race_conn,
  jsonb_set(:'convert_body','{requestId}',to_jsonb(gen_random_uuid())) as other_body
\gset
select dblink_connect('first',:'race_conn'||' application_name=atum_adoption_first');
select dblink_connect('second',:'race_conn'||' application_name=atum_adoption_second');
select dblink_exec('first','begin');
select result as converted from dblink('first',format('select atum.company_group_dm_convert(%L,%L,%L,%L)',
  :'creator',:'company',:'group_id',:'convert_body')) as t(result jsonb)
\gset
select dblink_send_query('second',format('select atum.company_group_dm_convert(%L,%L,%L,%L)',
  :'creator',:'company',:'group_id',:'other_body'));
do $race$
declare deadline timestamptz:=clock_timestamp()+interval '5 seconds';
begin
  loop
    perform pg_stat_clear_snapshot();
    exit when exists(select 1 from pg_stat_activity a
      where a.application_name='atum_adoption_second'
        and exists(select 1 from pg_stat_activity b where b.application_name='atum_adoption_first'
          and b.pid=any(pg_blocking_pids(a.pid))));
    if clock_timestamp()>deadline then raise exception 'second conversion did not overlap the first'; end if;
    perform pg_sleep(0.02);
  end loop;
end $race$;
select dblink_exec('first','commit');
select is((select count(*) from dblink_get_result('second',false) as t(result jsonb)),0::bigint,
  'the overlapping request returns no conversion receipt');
select matches(dblink_error_message('second'),'conversation_unavailable',
  'the losing request sees the retired source after the winner commits');
select is((select count(*) from atum_private.company_conversation_requests
    where company=:'company' and conversation=:'group_id' and operation='convert'),1::bigint,
  'distinct concurrent request IDs create one adoption ledger entry');
select dblink_disconnect('first'),dblink_disconnect('second');
\else
select atum.company_group_dm_convert(:'creator',:'company',:'group_id',:'convert_body') as converted
\gset
\endif
select is(:'converted'::jsonb->>'channelId',:'group_id','channel keeps the logical ID');
select is(:'converted'::jsonb->>'roomId','!original:w1.test','channel adopts the Matrix room with all existing events');
select is(atum.company_group_dm_convert(:'creator',:'company',:'group_id',:'convert_body'),
  jsonb_set(:'converted'::jsonb,'{replayed}','true'),'retry returns the same receipt');
select is(pg_temp.err(format('select atum.company_group_dm_convert(%L,%L,%L,%L)',
    :'creator',:'company',:'group_id',jsonb_set(:'convert_body','{displayName}','"Changed"'))),
  'PT409/matrix_request_conflict','a request cannot change the conversion input');
select is(pg_temp.err(format('select atum.company_group_dm_convert(%L,%L,%L,%L)',
    :'owner',:'company',:'group_id',jsonb_set(:'convert_body','{requestId}',to_jsonb(gen_random_uuid())))),
  'P0001/conversation_unavailable','another request cannot create a second adoption');
select is((select visibility from atum_private.company_channels where company=:'company' and id=:'group_id'),
  'private','adoption creates a private channel');
select is((select adopted_participant_digest from atum_private.company_channel_rooms where company=:'company' and channel=:'group_id'),
  :'group_digest','the platform records the immutable source participant digest');
select is((select room_digest from atum_private.company_channel_rooms where company=:'company' and channel=:'group_id'),
  repeat('b',64),'the platform records the original room witness');
select is(atum.company_conversation_read_v15(:'creator','directory',:'company',null)->'conversations',
  '[]'::jsonb,'legacy directory retires the source target');
select is(atum.company_workspace_list_v18(:'creator','conversations',:'company',null,null,null,null,20)->'items',
  '[]'::jsonb,'paged directory retires the source target');
select is(pg_temp.err(format('select atum.company_room_target_plan_v12(%L,%L,%L,%L,1)',
    :'controller',repeat('a',64),:'company',jsonb_build_object('kind','conversation','conversationId',:'group_id',
      'conversationKind','group_dm','participantSetDigest',:'group_digest'))),
  'PT409/participant_digest_mismatch','the old manager target cannot obtain a plan or acknowledge work');
select is(pg_temp.err(format('select atum.company_conversation_command_v15(%L,%L,%L,null,%L)',
    :'owner','open',:'company',:'open_body')),
  'P0001/conversation_unavailable','an old conversation-open receipt cannot expose the converted target');
select isnt(atum.company_conversation_command_v15(:'owner','open',:'company',null,
    jsonb_set(:'open_body','{requestId}',to_jsonb(gen_random_uuid())))#>>'{conversation,id}',
  :'group_id','the original participant set can open a fresh immutable group');
select is((select count(*)::int from atum_private.company_channel_admissions
  where company=:'company' and channel=:'group_id' and state='active'
    and member<>:'phone'),3,'all original participants are admitted');
select is(pg_temp.err(format('select atum.company_channel_read_v14(%L,%L,%L,%L)',:'observer','read',:'company',:'group_id')),
  'P0001/channel_unavailable','an unadmitted company member cannot read a private snapshot');
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',
    :'observer',:'company',:'group_id',jsonb_build_object('operation','join','requestId',gen_random_uuid(),
      'expectedChannelGeneration',:'converted'::jsonb->'channelGeneration'))),
  'P0001/channel_unavailable','private channel refuses self-join');
select ok(atum_private.company_channel_audience(:'phone',:'company',:'group_id'),
  'the private direct-add command provides the active admission before Matrix reconciliation');
select atum.matrix_human_user_record(:'phone','https://w1-authority.test','phone','@phone:w1.test');
select ok(atum.company_channel_room_plan_v11(:'controller',repeat('a',64),:'company',:'group_id',1)
  ->'desiredRecipients' @> jsonb_build_array(jsonb_build_object('userId','@phone:w1.test')),
  'the existing room manager roster will issue a Matrix invite to the added member');
select lives_ok(format('select atum_private.company_file_target_assert_v12(%L,%L,%L,1,1,false)',
    :'phone',:'company',jsonb_build_object('kind','conversation','conversation_id',:'group_id')),
  'an old conversation attachment follows the current channel audience');
select atum.company_channel_command_v14(:'creator',:'company',:'group_id',
  jsonb_build_object('operation','remove','requestId',gen_random_uuid(),'memberRef',:'phone_ref',
    'expectedChannelGeneration',:'converted'::jsonb->'channelGeneration','expectedAdmissionGeneration',1));
select is(pg_temp.err(format('select atum_private.company_file_target_assert_v12(%L,%L,%L,1,1,false)',
    :'phone',:'company',jsonb_build_object('kind','conversation','conversation_id',:'group_id'))),
  '42501/audience_revoked','removal immediately revokes old attachment references too');
select is(atum_private.company_file_reader_fence_v12(:'phone',:'company','conversation',:'group_id'),0::bigint,
  'old audience references no longer carry an active admission fence');

select is((select count(*) from atum_private.company_channel_adoption_failures where channel=:'group_id'),0::bigint,
  'an adoption gets time for the first acknowledgement');
update atum_private.company_conversations set converted_at=clock_timestamp()-interval '6 minutes' where id=:'group_id';
update atum_private.company_channel_rooms set updated_at=clock_timestamp()-interval '6 minutes' where channel=:'group_id';
select is((select failure_reason from atum_private.company_channel_adoption_failures where channel=:'group_id'),
  'adoption_reconciliation_stalled','a delayed conversion is visible to operators without changing lifecycle');
update atum_private.company_channel_rooms set reconciled_channel_generation=1,reconciled_authority_generation=1,
  reconciled_manager_epoch=1,reconciled_channel_state='active'
  where channel=:'group_id';
select is((select count(*) from atum_private.company_channel_adoption_failures where channel=:'group_id'),0::bigint,
  'a reconciliation acknowledgement clears the stall');
-- Exercise the receipt fence across two channel admissions without requiring
-- a second Matrix fixture to acknowledge the terminal leave.
update atum_private.company_channel_admissions set state='left',revoke_reason=null
  where channel=:'group_id' and member=:'creator';
select atum_private.company_channel_admit(:'company',:'group_id',:'creator','active');
select is(pg_temp.try_convert(:'creator',:'company',:'group_id',:'convert_body'),
  'P0001/conversation_unavailable','leaving and rejoining does not restore the original receipt');

-- Nine humans can enter a private channel through conversion of an eight-
-- person group. The eight-person cap only applies to the immutable source.
insert into atum_private.company_memberships(company,member,role,state,invited_by)
select :'company',(atum.matrix_resolve_principal('https://w1-authority.test','extra-'||i)->>'principal')::uuid,
  'member','active',:'owner' from generate_series(1,4) i;
select jsonb_agg(atum_private.company_member_ref(company,member)) as all_refs,
  jsonb_agg(atum_private.company_member_ref(company,member)) filter(where member<>:'phone'::uuid) as eight_refs
  from atum_private.company_memberships where company=:'company'
\gset
select atum.company_conversation_command_v15(:'owner','open',:'company',null,
  jsonb_build_object('requestId',gen_random_uuid(),'participantMemberRefs',:'eight_refs'::jsonb))#>>'{conversation,id}' as eight_group
\gset
update atum_private.company_conversations set state='active' where id=:'eight_group';
update atum_private.company_conversation_rooms
  set room='!eight:w1.test',room_digest=repeat('d',64),create_state='bound',policy_witness=repeat('e',64),
    reconciled_state='active',reconciled_generation=1,
    reconciled_authority_generation=(select generation from atum_private.company_workspaces where principal=:'company'),
    reconciled_manager_epoch=1,
    reconciled_members=(select array_agg(member order by member) from atum_private.company_conversation_participants
      where company=:'company' and conversation=:'eight_group')
  where company=:'company' and conversation=:'eight_group';
select is(atum.company_group_dm_convert(:'owner',:'company',:'eight_group',
    jsonb_set(:'convert_body','{requestId}',to_jsonb(gen_random_uuid())))->>'channelId',:'eight_group',
  'eight original participants can add a ninth by converting to a private channel');
select is((select count(*) from atum_private.company_channel_admissions
    where channel=:'eight_group' and state='active'),9::bigint,'8+1 becomes nine active private channel admissions');
alter table atum_private.company_conversation_participants disable trigger company_conversation_check_new_size;
select atum.company_conversation_command_v15(:'owner','open',:'company',null,
  jsonb_build_object('requestId',gen_random_uuid(),'participantMemberRefs',:'all_refs'::jsonb))#>>'{conversation,id}' as legacy_group
\gset
alter table atum_private.company_conversation_participants enable trigger company_conversation_check_new_size;
select is(pg_temp.try_convert(:'owner',:'company',:'legacy_group',
    jsonb_set(:'convert_body','{requestId}',to_jsonb(gen_random_uuid()))),
  'PT409/participant_limit','a legacy nine-participant group is too large to convert');

update atum_private.company_memberships set state='removed'
  where company=:'company' and member in (:'owner',:'admin');
select is((select generation from atum_private.company_conversations where id=:'group_id'),2::bigint,
  'company offboarding does not write a retired conversation generation');
select * from finish();
rollback;
