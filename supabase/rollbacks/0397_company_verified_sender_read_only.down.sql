-- Restores the 0334 predecessor, including its known PostgREST read-only bug.
begin;
create or replace function atum_private.company_verified_sender(
  p_company uuid,p_channel uuid,p_sender_user text
) returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare h atum_private.human_matrix_users;m atum_private.company_memberships;
  a atum_private.company_channel_admissions;v_ref text;
begin
  if p_sender_user is null or p_sender_user !~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$' then
    raise exception 'matrix_invalid';
  end if;
  select * into h from atum_private.human_matrix_users where matrix_user=p_sender_user;
  if not found then raise exception 'matrix_denied'; end if;
  select * into m from atum_private.company_memberships
    where company=p_company and member=h.principal and state='active';
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum_private.company_channel_admissions
    where company=p_company and channel=p_channel and member=m.member and state='active'
      and membership_epoch=m.admission_epoch;
  if not found then raise exception 'matrix_denied'; end if;
  v_ref:=atum_private.company_member_ref(p_company,m.member);
  if v_ref !~ '^[A-Za-z0-9_-]{43}$' then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('memberPrincipal',m.member,'memberRef',v_ref,'userId',h.matrix_user,
    'requesterMembershipEpoch',m.admission_epoch,'channelAdmissionGeneration',a.generation);
end $$;

create or replace function atum.company_board_verified_facts(
  p_controller uuid,p_credential_digest text,p_company uuid,p_channel uuid,p_room text,
  p_sender_user text,p_card uuid
) returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces;ch atum_private.company_channels;
  cp atum_private.company_board_channel_checkpoints;ai jsonb;ma atum.matrix_agents;
  ready text;sender jsonb;v_role text;v_scope text;v_assignee boolean:=false;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_room is null or p_room !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$' then
    raise exception 'matrix_denied';
  end if;
  select * into w from atum_private.company_workspaces where principal=p_company and retired_at is null;
  select * into ch from atum_private.company_channels
    where company=p_company and id=p_channel and state='active';
  ready:=atum_private.company_project_reader_ready_room(p_company,p_channel);
  ai:=atum_private.company_board_ai_binding(p_company);
  if w.principal is null or ch.id is null or ready is null or ready<>p_room
    or ai is null or ai->>'controller'<>p_controller::text
    or not coalesce((ai->>'enabled')::boolean,false) or ai->>'agent' is null then
    raise exception 'matrix_denied';
  end if;
  if p_card is not null and not exists(select 1 from atum_private.company_board_cards c
      where c.company=p_company and c.id=p_card) then
    raise exception 'matrix_not_found';
  end if;
  select * into ma from atum.matrix_agents
    where owner=p_company and principal=(ai->>'agent')::uuid;
  if ma.principal is null then raise exception 'matrix_denied'; end if;
  select * into cp from atum_private.company_board_channel_checkpoints
    where company=p_company and channel=p_channel;
  if cp.channel is null or cp.facts_stream_position<cp.observed_stream_position then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  sender:=atum_private.company_verified_sender(p_company,p_channel,p_sender_user);
  if (sender->>'memberPrincipal')::uuid=(ai->>'agent')::uuid
    or (sender->>'userId')=ma.matrix_user then raise exception 'matrix_denied'; end if;
  v_role:=atum_private.company_role_v13((sender->>'memberPrincipal')::uuid,p_company);
  if v_role not in ('owner','admin','member') then raise exception 'matrix_denied'; end if;
  if p_card is not null then
    v_assignee:=exists(select 1 from atum_private.company_board_card_members cm
      where cm.company=p_company and cm.card=p_card
        and cm.member=(sender->>'memberPrincipal')::uuid);
  end if;
  -- A stable publication scope for this exact channel authority. The board
  -- stores it on an accepted card; it never includes the event or the sender.
  v_scope:=ledger._fingerprint(jsonb_build_object('company',p_company,'channel',p_channel,
    'room',p_room,'authority',w.generation,'channelGeneration',ch.generation));
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'channelId',p_channel,
    'roomId',p_room,'memberPrincipal',(sender->>'memberPrincipal')::uuid,
    'memberRef',sender->>'memberRef','senderUserId',sender->>'userId',
    'agentPrincipal',(ai->>'agent')::uuid,'agentUserId',ma.matrix_user,'senderRole',v_role,
    'admissionGeneration',(sender->>'channelAdmissionGeneration')::bigint,
    'authorityGeneration',w.generation,'channelGeneration',ch.generation,
    'observedStreamPosition',cp.observed_stream_position,'factsStreamPosition',cp.facts_stream_position,
    'scopeDigest',v_scope,'cardAssignee',v_assignee);
end $$;

notify pgrst, 'reload schema';
commit;
