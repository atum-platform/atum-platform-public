-- Team Space C3 hosted-manager discovery and crash-safe conversation room binding.
begin;
set local lock_timeout='10s';
do $guard$ begin
  if to_regprocedure('atum.company_conversation_room_work_v12(uuid,text,uuid,uuid)') is not null
    or to_regprocedure('atum.company_conversation_room_lifecycle_v12(uuid,text,uuid,jsonb,jsonb)') is not null
    or to_regprocedure('atum.company_conversation_room_reset_unknown_create_v12(uuid,uuid,uuid,boolean)') is not null
    or to_regprocedure('atum.company_member_revoke_pre_0286(text,uuid,uuid,uuid,uuid,jsonb)') is not null
    or to_regprocedure('atum.company_member_removal_complete_pre_0286(uuid,text,uuid,uuid)') is not null
    or to_regprocedure('atum.company_room_target_reconciled_v12_pre_0286(uuid,text,uuid,jsonb,jsonb)') is not null
    or to_regprocedure('atum_private.company_conversation_projection_pre_0286(uuid,uuid,uuid)') is not null
    or to_regclass('atum_private.company_member_removal_conversations') is not null then
    raise exception '0286 apply refused: already applied or partial state';
  end if;
  if to_regprocedure('atum.company_room_target_reconciled_v12(uuid,text,uuid,jsonb,jsonb)') is null then
    raise exception '0286 refused: apply 0279 first';
  end if;
  if exists(select 1 from atum_private.company_conversation_rooms where room is not null) then
    raise exception '0286 refused: existing conversation room lacks exact binding metadata';
  end if;
end $guard$;

alter table atum_private.company_conversation_rooms
  add column attempt uuid not null default gen_random_uuid(),
  add column create_state text not null default 'new' check(create_state in ('new','unknown','bound')),
  add column room_digest text check(room_digest is null or room_digest~'^[a-f0-9]{64}$'),
  add column unknown_create_reset_at timestamptz,
  add column unknown_create_reset_attempt uuid,
  add constraint company_conversation_room_binding_complete check(
    (room is null and room_digest is null and create_state in ('new','unknown'))
    or (room is not null and room_digest is not null and create_state='bound')),
  add constraint company_conversation_room_reset_complete check(
    (unknown_create_reset_at is null)=(unknown_create_reset_attempt is null));

create table atum_private.company_member_removal_conversations(
  company uuid not null,member uuid not null,conversation uuid not null,
  effect_state text not null default 'none' check(effect_state in ('none','unknown','bound')),
  room text,room_generation bigint check(room_generation is null or room_generation>0),
  banned_at timestamptz,
  primary key(company,member,conversation),
  foreign key(company,member) references atum_private.company_memberships(company,member),
  foreign key(company,conversation) references atum_private.company_conversations(company,id),
  check((effect_state='bound')=(room is not null)),
  check((room is null)=(room_generation is null)),
  check(banned_at is null or effect_state='bound')
);
alter table atum_private.company_member_removal_conversations enable row level security;
revoke all on atum_private.company_member_removal_conversations from public,anon,authenticated,service_role;

-- 0279 exposed a bound room as ready before the manager had acknowledged one
-- exact roster/policy pass. Preserve its body for rollback, then make the
-- frozen room union honest: only an exact current witness exposes a room id.
alter function atum_private.company_conversation_projection(uuid,uuid,uuid)
  rename to company_conversation_projection_pre_0286;
create function atum_private.company_conversation_projection(p_actor uuid,p_company uuid,p_conversation uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_conversations; cr atum_private.company_conversation_rooms;
  w atum_private.company_workspaces; m atum_private.company_channel_manager; v_participants jsonb; v_room jsonb;
begin
  if not atum_private.company_conversation_audience(p_actor,p_company,p_conversation)
    then raise exception 'conversation_unavailable'; end if;
  select * into c from atum_private.company_conversations where company=p_company and id=p_conversation;
  select * into cr from atum_private.company_conversation_rooms where company=c.company and conversation=c.id;
  select * into w from atum_private.company_workspaces where principal=c.company;
  select * into m from atum_private.company_channel_manager where singleton and assignment_state='active';
  select coalesce(jsonb_agg(jsonb_build_object('memberRef',r.member_ref,'admissionEpoch',p.admission_epoch,
    'handle',case when membership.state='active' and membership.admission_epoch=p.admission_epoch
      then atum_private.company_member_handle(p.member) end,'displayName',null)
    order by convert_to(r.member_ref,'UTF8')),'[]'::jsonb)
    into v_participants from atum_private.company_conversation_participants p
    join atum_private.company_member_refs r on r.company=p.company and r.member=p.member
    join atum_private.company_memberships membership on membership.company=p.company and membership.member=p.member
    where p.company=p_company and p.conversation=p_conversation;
  v_room:=case
    when cr.room is not null and cr.policy_witness is not null and m.singleton
      and cr.reconciled_authority_generation=w.generation and cr.reconciled_generation=c.generation
      and cr.reconciled_manager_epoch=m.assignment_epoch
      and cr.reconciled_state=case when c.state='read_only' then 'read_only' else 'active' end
      then jsonb_build_object('state','ready','roomId',cr.room)
    when cr.room is not null then jsonb_build_object('state','reconciling','roomId',null)
    when cr.create_state='unknown' then jsonb_build_object('state','provisioning','roomId',null)
    else jsonb_build_object('state','not_provisioned','roomId',null) end;
  return jsonb_build_object('id',c.id,'companyId',c.company,'kind',c.kind,'state',c.state,
    'participants',v_participants,'participantSetDigest',c.participant_digest,
    'authorityGeneration',w.generation,'conversationGeneration',c.generation,
    'room',v_room,'hidden',coalesce((select hidden from atum_private.company_conversation_hidden
      where conversation=c.id and member=p_actor),false));
end $$;

-- Extend the already-applied offboarding wrappers without editing them. A
-- conversation-only Matrix grant must enter revoking, and completion must wait
-- for every possible room to be absent or carry a fresh ban witness.
alter function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
  rename to company_member_revoke_pre_0286;
create function atum.company_member_revoke(
  p_entry text,p_caller uuid,p_company uuid,p_member uuid,p_request uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_before_state text; v_result jsonb;
begin
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  select state into v_before_state from atum_private.company_memberships
    where company=p_company and member=p_member for update;
  v_result:=atum.company_member_revoke_pre_0286(p_entry,p_caller,p_company,p_member,p_request,p_input);
  if v_before_state='active' and v_result->>'outcome' in ('revoking','removed') then
    insert into atum_private.company_member_removal_conversations(company,member,conversation)
      select p_company,p_member,p.conversation from atum_private.company_conversation_participants p
      where p.company=p_company and p.member=p_member
      on conflict(company,member,conversation) do nothing;
    update atum_private.company_member_removal_conversations x set
      effect_state=case when r.room is not null then 'bound'
        when r.create_state='unknown' then 'unknown' else 'none' end,
      room=r.room,room_generation=case when r.room is null then null else c.generation end,
      banned_at=case when r.room is null or x.room is distinct from r.room
        or x.room_generation is distinct from c.generation then null else x.banned_at end
      from atum_private.company_conversation_rooms r join atum_private.company_conversations c
        on c.company=r.company and c.id=r.conversation
      where x.company=p_company and x.member=p_member and r.company=x.company and r.conversation=x.conversation;
    if v_result->>'outcome'='removed' and exists(
      select 1 from atum_private.company_member_removal_conversations x
      where x.company=p_company and x.member=p_member
        and (x.effect_state='unknown' or x.effect_state='bound' and x.banned_at is null)
    ) then
      update atum_private.company_memberships set state='revoking'
        where company=p_company and member=p_member and state='removed';
      if found then v_result:=jsonb_set(v_result,'{outcome}','"revoking"'::jsonb); end if;
    end if;
  end if;
  return v_result;
end $$;

alter function atum.company_member_removal_complete(uuid,text,uuid,uuid)
  rename to company_member_removal_complete_pre_0286;
create function atum.company_member_removal_complete(
  p_controller uuid,p_credential_digest text,p_company uuid,p_member uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  perform 1 from atum_private.company_memberships
    where company=p_company and member=p_member and state='revoking' for update;
  if not found then raise exception 'matrix_denied'; end if;
  insert into atum_private.company_member_removal_conversations(company,member,conversation)
    select p_company,p_member,p.conversation from atum_private.company_conversation_participants p
    where p.company=p_company and p.member=p_member
    on conflict(company,member,conversation) do nothing;
  update atum_private.company_member_removal_conversations x set
    effect_state=case when r.room is not null then 'bound'
      when r.create_state='unknown' then 'unknown' else 'none' end,
    room=r.room,room_generation=case when r.room is null then null else c.generation end,
    banned_at=case when r.room is null or x.room is distinct from r.room
      or x.room_generation is distinct from c.generation then null else x.banned_at end
    from atum_private.company_conversation_rooms r join atum_private.company_conversations c
      on c.company=r.company and c.id=r.conversation
    where x.company=p_company and x.member=p_member and r.company=x.company and r.conversation=x.conversation;
  if exists(select 1 from atum_private.company_member_removal_conversations x
      where x.company=p_company and x.member=p_member
        and (x.effect_state='unknown' or x.effect_state='bound' and x.banned_at is null))
    then raise exception 'matrix_denied'; end if;
  return atum.company_member_removal_complete_pre_0286(
    p_controller,p_credential_digest,p_company,p_member);
end $$;

create function atum_private.company_conversation_room_lifecycle_projection_v12(
  p_manager atum_private.company_channel_manager,
  p_company uuid,p_target jsonb,p_plan jsonb,p_room atum_private.company_conversation_rooms
) returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('schemaVersion',2,'companyId',p_company,'target',p_target,
    'attemptId',p_room.attempt,'state',case
      when p_room.room is null and p_room.create_state='new' then 'new'
      when p_room.room is null then 'unknown'
      when p_room.reconciled_authority_generation=(p_plan->>'companyGeneration')::bigint
        and p_room.reconciled_generation=(p_plan->>'targetGeneration')::bigint
        and p_room.reconciled_manager_epoch=p_manager.assignment_epoch
        and p_room.policy_witness is not null then 'ready'
      else 'bound' end,
    'companyGeneration',(p_plan->>'companyGeneration')::bigint,
    'targetGeneration',(p_plan->>'targetGeneration')::bigint,
    'assignmentEpoch',p_manager.assignment_epoch,'managerUserId',p_manager.matrix_user,
    'roomId',p_room.room,'roomDigest',p_room.room_digest)
$$;

create function atum.company_conversation_room_work_v12(
  p_controller uuid,p_digest text,p_after_company uuid default null,p_after_conversation uuid default null
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager; v_items jsonb; v_next jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_digest)
    or ((p_after_company is null)!=(p_after_conversation is null)) then raise exception 'matrix_denied'; end if;
  select * into m from atum_private.company_channel_manager where singleton and controller=p_controller
    and assignment_state='active' for share;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  with due as (
    select c.company,c.id,c.kind,c.participant_digest,row_number() over(order by c.company,c.id) page_row
    from atum_private.company_conversations c
    join atum_private.company_conversation_rooms r on r.company=c.company and r.conversation=c.id
    join atum_private.company_workspaces w on w.principal=c.company
    join atum.principals p on p.id=c.company and p.kind='organization' and p.state='active'
    where (p_after_company is null or (c.company,c.id)>(p_after_company,p_after_conversation))
      and (r.room is null or r.reconciled_authority_generation<>w.generation
        or r.reconciled_generation<>c.generation or r.reconciled_manager_epoch<>m.assignment_epoch
        or r.reconciled_state is distinct from case when c.state='read_only' then 'read_only' else 'active' end
        or exists(select 1 from atum_private.company_conversation_participants cp
          join atum_private.company_memberships cm on cm.company=cp.company and cm.member=cp.member
          where cp.company=c.company and cp.conversation=c.id and cm.state='active'
            and cm.admission_epoch=cp.admission_epoch and (select count(*) from atum.principal_identities i
              join atum_private.human_matrix_users hu on hu.principal=i.principal and hu.issuer=i.issuer
                and hu.mas_user=i.subject
              where i.principal=cp.member and i.issuer=w.issuer)<>1))
    order by c.company,c.id limit 101
  )
  select coalesce((select jsonb_agg(jsonb_build_object('companyId',company,'target',jsonb_build_object(
      'kind','conversation','conversationId',id,'conversationKind',kind,'participantSetDigest',participant_digest))
      order by company,id) from due where page_row<=100),'[]'::jsonb),
    case when (select count(*) from due)>100 then (select jsonb_build_object('companyId',company,
      'conversationId',id) from due where page_row=100) else null end into v_items,v_next;
  return jsonb_build_object('schemaVersion',2,'assignmentEpoch',m.assignment_epoch,'items',v_items,'nextCursor',v_next);
end $$;

create function atum.company_conversation_room_lifecycle_v12(
  p_controller uuid,p_digest text,p_company uuid,p_target jsonb,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager;c atum_private.company_conversations;
  r atum_private.company_conversation_rooms;v_plan jsonb;v_result jsonb;v_operation text;v_allowed boolean:=false;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>12288
    or p_input->>'schemaVersion'<>'2' or p_input->>'companyId' is distinct from p_company::text
    or p_input->'target' is distinct from p_target or jsonb_typeof(p_input->'assignmentEpoch')<>'number'
    or jsonb_typeof(p_input->'operation')<>'string' then raise exception 'matrix_invalid'; end if;
  v_operation:=p_input->>'operation';
  select * into m from atum_private.company_channel_manager where singleton and controller=p_controller
    and assignment_state='active' for share;
  if not found or (p_input->>'assignmentEpoch')::bigint<>m.assignment_epoch
    then raise exception 'matrix_denied'; end if;
  v_plan:=atum.company_room_target_plan_v12(p_controller,p_digest,p_company,p_target,m.assignment_epoch);
  if p_target->>'kind'<>'conversation' then raise exception 'unsupported_target_kind' using errcode='PT409'; end if;
  select * into c from atum_private.company_conversations where company=p_company
    and id=(p_target->>'conversationId')::uuid for update;
  if not found or c.kind<>p_target->>'conversationKind' or c.participant_digest<>p_target->>'participantSetDigest'
    then raise exception 'participant_digest_mismatch' using errcode='PT409'; end if;
  select * into r from atum_private.company_conversation_rooms where company=p_company and conversation=c.id for update;
  if v_operation='plan' then
    if (select count(*) from jsonb_object_keys(p_input))<>5 then raise exception 'matrix_invalid'; end if;
    return atum_private.company_conversation_room_lifecycle_projection_v12(m,p_company,p_target,v_plan,r);
  end if;
  if jsonb_typeof(p_input->'attemptId')<>'string' or (p_input->>'attemptId')::uuid<>r.attempt
    or jsonb_typeof(p_input->'planGeneration')<>'number'
    or (p_input->>'planGeneration')::bigint<>(v_plan->>'targetGeneration')::bigint
    or jsonb_typeof(p_input->'holderId')<>'string'
    or coalesce(p_input->>'holderId','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'leaseToken')<>'string' or length(p_input->>'leaseToken') not between 32 and 512
    or coalesce(p_input->>'leaseToken','')!~'^[A-Za-z0-9_-]+$' then raise exception 'stale_plan' using errcode='PT409'; end if;
  perform atum_private.company_channel_manager_assert_term(p_controller,p_digest,m.executor,
    (p_input->>'holderId')::uuid,p_input->>'leaseToken',m.assignment_epoch);
  if v_operation='begin_create' then
    if (select count(*) from jsonb_object_keys(p_input))<>9 then raise exception 'matrix_invalid'; end if;
    if r.room is null and r.create_state='new' then
      update atum_private.company_conversation_rooms set create_state='unknown',updated_at=clock_timestamp()
        where company=p_company and conversation=c.id returning * into r;v_allowed:=true;
    end if;
  elsif v_operation='bind' then
    if (select count(*) from jsonb_object_keys(p_input))<>11 or r.create_state='new'
      or coalesce(p_input->>'roomId','')!~'^![!-9;-~]{1,255}:[!-~]{1,255}$'
      or coalesce(p_input->>'roomDigest','')!~'^[a-f0-9]{64}$' then raise exception 'matrix_invalid'; end if;
    if r.room is not null and (r.room<>p_input->>'roomId' or r.room_digest<>p_input->>'roomDigest')
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    update atum_private.company_conversation_rooms set room=p_input->>'roomId',room_digest=p_input->>'roomDigest',
      create_state='bound',updated_at=clock_timestamp() where company=p_company and conversation=c.id returning * into r;
  else raise exception 'matrix_invalid'; end if;
  v_result:=atum_private.company_conversation_room_lifecycle_projection_v12(m,p_company,p_target,v_plan,r)
    ||jsonb_build_object('operation',v_operation);
  if v_operation='begin_create' then v_result:=v_result||jsonb_build_object('createAllowed',v_allowed); end if;
  return v_result;
end $$;

-- SQL cannot inspect Matrix. This service-role operator RPC accepts only an
-- explicit exact-attempt statement that the immutable binding search found no
-- room, and only after the unknown create has been quiet for ten minutes. The
-- fresh random attempt fences every late result from the abandoned attempt.
create function atum.company_conversation_room_reset_unknown_create_v12(
  p_company uuid,p_conversation uuid,p_attempt uuid,p_provider_absent boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_conversation_rooms; v_new uuid;
begin
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  if not found then raise exception 'matrix_denied'; end if;
  select * into r from atum_private.company_conversation_rooms
    where company=p_company and conversation=p_conversation for update;
  if not found or p_provider_absent is not true or p_attempt is null or r.attempt<>p_attempt
    or r.create_state<>'unknown' or r.room is not null or r.room_digest is not null
    or r.updated_at>clock_timestamp()-interval '10 minutes'
    then raise exception 'matrix_denied'; end if;
  v_new:=gen_random_uuid();
  update atum_private.company_conversation_rooms set
    attempt=v_new,create_state='new',unknown_create_reset_at=clock_timestamp(),
    unknown_create_reset_attempt=r.attempt,updated_at=clock_timestamp()
    where company=p_company and conversation=p_conversation;
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'conversationId',p_conversation,
    'abandonedAttemptId',r.attempt,'attemptId',v_new,'state','new');
end $$;

-- 0279 acknowledges the Matrix policy before attempting removal completion.
-- Its call now reaches the conversation-aware gate above and remains pending;
-- record this exact ban witness, retry completion, then carry only that
-- completion generation across already-current room witnesses.
alter function atum.company_room_target_reconciled_v12(uuid,text,uuid,jsonb,jsonb)
  rename to company_room_target_reconciled_v12_pre_0286;
create function atum.company_room_target_reconciled_v12(
  p_controller uuid,p_digest text,p_company uuid,p_target jsonb,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb; v_before bigint; v_after bigint; v_member uuid;
begin
  select generation into v_before from atum_private.company_workspaces where principal=p_company;
  v_result:=atum.company_room_target_reconciled_v12_pre_0286(
    p_controller,p_digest,p_company,p_target,p_input);
  if p_target->>'kind'<>'conversation' then return v_result; end if;
  update atum_private.company_member_removal_conversations x set
    effect_state='bound',room=r.room,room_generation=c.generation,
    banned_at=clock_timestamp()
    from atum_private.company_conversation_rooms r
    join atum_private.company_conversations c on c.company=r.company and c.id=r.conversation
    join atum_private.company_member_refs mr on mr.company=p_company
    where x.company=p_company and x.conversation=(p_target->>'conversationId')::uuid
      and mr.member=x.member and r.company=x.company and r.conversation=x.conversation and r.room is not null
      and exists(select 1 from jsonb_array_elements_text(p_input->'bannedMemberRefs') b
        where b.value=mr.member_ref);
  for v_member in select mr.member from atum_private.company_member_refs mr
      where mr.company=p_company and exists(select 1 from jsonb_array_elements_text(p_input->'bannedMemberRefs') b
        where b.value=mr.member_ref) loop
    if exists(select 1 from atum_private.company_memberships
        where company=p_company and member=v_member and state='revoking') then
      begin
        perform atum.company_member_removal_complete(p_controller,p_digest,p_company,v_member);
      exception when raise_exception then
        if sqlerrm<>'matrix_denied' then raise; end if;
      end;
    end if;
  end loop;
  select generation into v_after from atum_private.company_workspaces where principal=p_company;
  if v_after>v_before then
    update atum_private.company_channel_rooms set reconciled_authority_generation=v_after,
      updated_at=clock_timestamp() where company=p_company and reconciled_authority_generation=v_before;
    update atum_private.company_conversation_rooms set reconciled_authority_generation=v_after,
      updated_at=clock_timestamp() where company=p_company and reconciled_authority_generation=v_before;
  end if;
  return v_result;
end $$;

revoke all on function atum_private.company_conversation_room_lifecycle_projection_v12(
  atum_private.company_channel_manager,uuid,jsonb,jsonb,atum_private.company_conversation_rooms),
  atum_private.company_conversation_projection(uuid,uuid,uuid),
  atum_private.company_conversation_projection_pre_0286(uuid,uuid,uuid),
  atum.company_member_revoke_pre_0286(text,uuid,uuid,uuid,uuid,jsonb),
  atum.company_member_removal_complete_pre_0286(uuid,text,uuid,uuid),
  atum.company_room_target_reconciled_v12_pre_0286(uuid,text,uuid,jsonb,jsonb),
  atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb),
  atum.company_member_removal_complete(uuid,text,uuid,uuid),
  atum.company_room_target_reconciled_v12(uuid,text,uuid,jsonb,jsonb),
  atum.company_conversation_room_work_v12(uuid,text,uuid,uuid),
  atum.company_conversation_room_lifecycle_v12(uuid,text,uuid,jsonb,jsonb),
  atum.company_conversation_room_reset_unknown_create_v12(uuid,uuid,uuid,boolean)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_conversation_room_work_v12(uuid,text,uuid,uuid),
  atum.company_conversation_room_lifecycle_v12(uuid,text,uuid,jsonb,jsonb),
  atum.company_conversation_room_reset_unknown_create_v12(uuid,uuid,uuid,boolean),
  atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb),
  atum.company_member_removal_complete(uuid,text,uuid,uuid),
  atum.company_room_target_reconciled_v12(uuid,text,uuid,jsonb,jsonb) to service_role;
commit;
