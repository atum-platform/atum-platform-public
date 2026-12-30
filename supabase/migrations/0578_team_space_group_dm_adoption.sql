-- Adopt a reconciled group DM in place. The channel keeps the group's ID and
-- room ID. Only the immutable create binding keeps its original target kind.
begin;
set local lock_timeout='10s';

alter table atum_private.company_conversations add column converted_at timestamptz;
alter table atum_private.company_conversations drop constraint company_conversations_company_participant_digest_key;
create unique index company_conversations_current_participant_set
  on atum_private.company_conversations(company,participant_digest) where converted_at is null;

alter table atum_private.company_channel_rooms add column adopted_participant_digest text
  check(adopted_participant_digest is null or
    (adopted_participant_digest ~ '^[a-f0-9]{64}$' and room is not null));

-- Operators can detect a stalled first acknowledgement without marking the
-- lifecycle failed or removing the room from the controller's retry queue.
create view atum_private.company_channel_adoption_failures as
  select r.company,r.channel,r.room,c.converted_at,
    coalesce(r.failure_reason,'adoption_reconciliation_stalled') as failure_reason
  from atum_private.company_channel_rooms r
  join atum_private.company_conversations c on c.company=r.company and c.id=r.channel
  where r.adopted_participant_digest is not null and c.converted_at is not null
    and (r.failure_reason is not null or (
      r.reconciled_channel_generation=0
      and greatest(c.converted_at,r.updated_at)<=statement_timestamp()-interval '5 minutes'));
revoke all on atum_private.company_channel_adoption_failures from public,anon,authenticated,service_role;

-- Adapt the current SQL definitions at their exact seams, preserving the
-- untouched authority, paging, and request-ledger logic.
do $update$
declare patch record; definition text;
begin
  for patch in select * from (values
    ('atum_private.company_conversation_capacity_guard()',
      'where company=new.company and participant_digest=new.participant_digest',
      'where company=new.company and converted_at is null and participant_digest=new.participant_digest'),
    ('atum_private.company_conversation_capacity_guard()',
      'where company=new.company)>=100',
      'where company=new.company and converted_at is null)>=100'),
    ('atum_private.company_conversation_audience(uuid,uuid,uuid)',
      'where p.company=p_company',
      'join atum_private.company_conversations c on c.company=p.company and c.id=p.conversation and c.converted_at is null where p.company=p_company'),
    ('atum_private.company_conversation_membership_changed()',
      'where c.company=new.company and c.state<>''read_only''',
      'where c.company=new.company and c.converted_at is null and c.state<>''read_only'''),
    ('atum.company_conversation_command_v15(uuid,text,uuid,uuid,jsonb)',
      'on conflict(company,participant_digest) do update',
      'on conflict(company,participant_digest) where converted_at is null do update'),
    ('atum.company_conversation_read_v15(uuid,text,uuid,uuid)',
      'c.id=p.conversation',
      'c.id=p.conversation and c.converted_at is null'),
    ('atum.company_workspace_list_v18_pre_0389(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer)',
      'c.id=p.conversation',
      'c.id=p.conversation and c.converted_at is null'),
    ('atum.company_room_target_plan_v12(uuid,text,uuid,jsonb,bigint)',
      'and kind=p_target->>''conversationKind'' for update',
      'and kind=p_target->>''conversationKind'' and converted_at is null for update'),
    ('atum.company_member_revoke_pre_0390(text,uuid,uuid,uuid,uuid,jsonb)',
      'where p.company=p_company and p.member=p_member',
      'join atum_private.company_conversations cv on cv.company=p.company and cv.id=p.conversation and cv.converted_at is null where p.company=p_company and p.member=p_member'),
    ('atum.company_member_removal_complete(uuid,text,uuid,uuid)',
      'where p.company=p_company and p.member=p_member',
      'join atum_private.company_conversations cv on cv.company=p.company and cv.id=p.conversation and cv.converted_at is null where p.company=p_company and p.member=p_member'),
    ('atum_private.company_channel_room_plan(jsonb,atum_private.company_channel_rooms)',
      $a$'reconciledChannelState',p_room.reconciled_channel_state
  )$a$,
      $b$'reconciledChannelState',p_room.reconciled_channel_state
  ) || case when p_room.adopted_participant_digest is null then '{}'::jsonb
    else jsonb_build_object('adoption',jsonb_build_object(
      'participantSetDigest',p_room.adopted_participant_digest,'roomDigest',p_room.room_digest)) end$b$),
    ('atum_private.company_file_target_assert_v12(uuid,uuid,jsonb,bigint,bigint,boolean)',
      $a$v_target:=(p_audience->>'conversation_id')::uuid;
    if not atum_private.company_conversation_audience$a$,
      $b$v_target:=(p_audience->>'conversation_id')::uuid;
    if exists(select 1 from atum_private.company_conversations
        where company=p_company and id=v_target and converted_at is not null) then
      if p_write or not atum_private.company_channel_audience(p_actor,p_company,v_target)
        then raise exception 'audience_revoked' using errcode='42501'; end if;
      return;
    end if;
    if not atum_private.company_conversation_audience$b$),
    ('atum_private.company_file_reader_fence_v12(uuid,uuid,text,uuid)',
      $a$when p_kind='conversation' and atum_private.company_conversation_audience$a$,
      $b$when p_kind='conversation' and exists(select 1 from atum_private.company_conversations
        where company=p_company and id=p_target and converted_at is not null)
      then atum_private.company_file_reader_fence_v12(p_actor,p_company,'channel',p_target)
    when p_kind='conversation' and atum_private.company_conversation_audience$b$)
  ) as replacements(signature,old,new) loop
    definition:=pg_get_functiondef(patch.signature::regprocedure);
    if array_length(string_to_array(definition,patch.old),1) is distinct from 2 then
      raise exception '0578 unexpected predecessor: %',patch.signature;
    end if;
    execute replace(definition,patch.old,patch.new);
  end loop;
end $update$;

create function atum.company_group_dm_convert(
  p_actor uuid,p_company uuid,p_conversation uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  workspace atum_private.company_workspaces;
  origin atum_private.company_conversations;
  source atum_private.company_conversation_rooms;
  prior atum_private.company_conversation_requests;
  request_id uuid;
  actor_role text;
  original_members uuid[];
  added_member uuid;
  original_member uuid;
  result jsonb;
  admission jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['displayName','expectedConversationGeneration','memberRef','requestId']::text[]
    or coalesce(p_input->>'requestId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or coalesce(p_input->>'memberRef','') !~ '^[A-Za-z0-9_-]{43}$'
    or coalesce(p_input->>'expectedConversationGeneration','') !~ '^[1-9][0-9]{0,15}$'
    or jsonb_typeof(p_input->'expectedConversationGeneration') is distinct from 'number'
    or jsonb_typeof(p_input->'displayName') is distinct from 'string'
    or length(p_input->>'displayName') not between 1 and 80
    or p_input->>'displayName'<>btrim(p_input->>'displayName') or p_input->>'displayName'~'[[:cntrl:]]'
    then raise exception 'matrix_invalid'; end if;
  request_id:=(p_input->>'requestId')::uuid;
  -- Same request → workspace order as open/expand. The controller takes
  -- workspace before conversation and room, so either path sees one owner.
  perform pg_advisory_xact_lock(hashtextextended('conversation:'||p_actor::text||':'||request_id::text,279));
  select * into workspace from atum_private.company_workspaces
    where principal=p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  actor_role:=atum_private.company_role_v13(p_actor,p_company);
  select * into prior from atum_private.company_conversation_requests where request=request_id;
  if found then
    if (prior.actor,prior.operation,prior.company,prior.conversation,prior.input) is distinct from
      (p_actor,'convert',p_company,p_conversation,p_input)
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    if not atum_private.company_channel_audience(p_actor,p_company,p_conversation)
      or not exists(select 1 from atum_private.company_channel_admissions
        where company=p_company and channel=p_conversation and member=p_actor and generation=1)
      then raise exception 'conversation_unavailable'; end if;
    return jsonb_set(prior.result,'{replayed}','true'::jsonb);
  end if;

  if not atum_private.company_conversation_audience(p_actor,p_company,p_conversation)
    then raise exception 'conversation_unavailable'; end if;
  select * into origin from atum_private.company_conversations
    where company=p_company and id=p_conversation for update;
  if origin.kind<>'group_dm' or origin.generation<>(p_input->>'expectedConversationGeneration')::bigint
    then raise exception 'participant_set_conflict' using errcode='PT409'; end if;
  if workspace.channel_creation_policy='admins_only' and actor_role not in ('owner','admin')
    then raise exception 'channel_creation_restricted'; end if;
  select array_agg(p.member order by p.member) into original_members
    from atum_private.company_conversation_participants p
    where p.company=p_company and p.conversation=p_conversation;
  if coalesce(cardinality(original_members),0) not between 3 and 8
    then raise exception 'participant_limit' using errcode='PT409'; end if;
  select * into source from atum_private.company_conversation_rooms
    where company=p_company and conversation=p_conversation for update;
  -- An exact up-to-date witness keeps the conversion from bypassing pending
  -- company offboarding or adopting an incompletely provisioned room.
  if source.room is null or origin.state<>'active'
    or source.reconciled_authority_generation<>workspace.generation
    or source.reconciled_generation<>origin.generation
    or source.policy_witness is null or source.reconciled_state is distinct from 'active'
    or source.reconciled_members is distinct from original_members
    or source.reconciled_exclusions<>'{}'
    or not exists(select 1 from atum_private.company_channel_manager
      where singleton and assignment_state='active' and assignment_epoch=source.reconciled_manager_epoch)
    or exists(select 1 from atum_private.company_conversation_participants p
      join atum_private.company_memberships m on m.company=p.company and m.member=p.member
      where p.company=p_company and p.conversation=p_conversation
        and (m.state<>'active' or m.admission_epoch<>p.admission_epoch))
    then raise exception 'conversation_read_only' using errcode='PT409'; end if;

  select r.member into added_member from atum_private.company_member_refs r
    join atum_private.company_memberships m on m.company=r.company and m.member=r.member
    join atum.principals h on h.id=m.member
    where r.company=p_company and r.member_ref=p_input->>'memberRef' and m.state='active'
      and h.kind='human' and h.state='active';
  if added_member is null or added_member=any(original_members)
    then raise exception 'participant_unavailable'; end if;

  insert into atum_private.company_channels(id,company,display_name,visibility,created_by)
    values(origin.id,p_company,p_input->>'displayName','private',p_actor);
  foreach original_member in array original_members loop
    perform atum_private.company_channel_admit(p_company,origin.id,original_member,'active');
  end loop;
  update atum_private.company_channel_rooms set room=source.room,room_digest=source.room_digest,
    create_attempted=true,adopted_participant_digest=origin.participant_digest
    where company=p_company and channel=origin.id;
  update atum_private.company_conversations set converted_at=clock_timestamp(),generation=generation+1
    where company=p_company and id=origin.id;
  delete from atum_private.company_conversation_rooms
    where company=p_company and conversation=origin.id;
  -- The existing private direct-add authority supplies the active admission.
  -- The room manager issues the actual Matrix invite after validating adoption.
  admission:=atum.company_channel_command_v15(p_actor,p_company,origin.id,jsonb_build_object(
    'operation','add','memberRef',p_input->>'memberRef','requestId',gen_random_uuid(),'expectedChannelGeneration',1));
  result:=jsonb_build_object('schemaVersion',1,'channelId',origin.id,'roomId',source.room,
    'channelGeneration',admission->'channelGeneration','replayed',false);
  insert into atum_private.company_conversation_requests(actor,request,operation,company,conversation,input,result)
    values(p_actor,request_id,'convert',p_company,p_conversation,p_input,result);
  return result;
end $$;
revoke all on function atum.company_group_dm_convert(uuid,uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.company_group_dm_convert(uuid,uuid,uuid,jsonb) to service_role;
commit;
