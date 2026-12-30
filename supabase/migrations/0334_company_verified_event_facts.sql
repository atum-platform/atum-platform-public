-- 0334: read-only trusted facts for the Shell's authoritative Matrix re-fetch.
--
-- Company AI intake and company-board evidence accept only the controller's
-- claimed (executor|company/channel, room, event). The Shell re-fetches the
-- event and room state from Synapse with the dedicated room-verifier bearer,
-- then needs the platform's non-Matrix facts for exactly that sender: the
-- principal, member reference, current membership/admission generations and
-- the CoS binding. Those live in tables no API role may read, so expose two
-- narrow, read-only, controller-credentialed functions.
--
-- These functions never decide that a Matrix event is valid. They only answer
-- for the database side, and they fail closed (`matrix_denied`) for a room that
-- is not the channel's ready binding, a sender without a current active
-- membership and channel admission, or a CoS not bound to this controller.
-- Nothing here writes, and nothing here is reachable by anon/authenticated.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regprocedure('atum.company_ai_verified_facts(uuid,text,uuid,text,text)') is not null
    or to_regprocedure('atum.company_board_verified_room(uuid,text,uuid,uuid)') is not null
    or to_regprocedure('atum.company_board_verified_facts(uuid,text,uuid,uuid,text,text,uuid)') is not null
  then raise exception '0334 apply refused: already applied or partial 0334 state'; end if;
  -- 0321 is deliberately not an install dependency: the Company AI fact
  -- reader only runs when that lane is present, and the board reader tolerates
  -- its absence through company_board_ai_binding. This keeps 0334 peelable and
  -- reappliable with the board stack alone.
  if to_regclass('atum_private.company_board_channel_checkpoints') is null
    or to_regprocedure('atum_private.company_project_reader_ready_room(uuid,uuid)') is null
    or to_regprocedure('atum_private.company_channel_room_projection(uuid,uuid)') is null
    or to_regprocedure('atum_private.company_role_v13(uuid,uuid)') is null then
    raise exception '0334 refused: apply 0231, 0278 and 0326 first';
  end if;
end $guard$;

-- The one sender/admission proof both readers share. A human matrix user id is
-- unique; the principal must be an active company member whose current admission
-- epoch holds an active admission to this exact channel.
create function atum_private.company_verified_sender(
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

-- Company AI: executor -> company + CoS; room -> the one ready channel binding.
create function atum.company_ai_verified_facts(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_room text,p_sender_user text
) returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare a_company uuid;a_agent uuid;e_id uuid;x_id uuid;ma_user text;
  w atum_private.company_workspaces;ch atum_private.company_channels;
  room_doc jsonb;sender jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_room is null or p_room !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$' then
    raise exception 'matrix_denied';
  end if;
  -- Avoid a row type from 0321 so this file can be peeled and reapplied with
  -- the board stack alone; a missing 0321 still fails closed at call time.
  select ai.company,ai.agent into a_company,a_agent from atum_private.company_ai_agents ai
    where ai.executor=p_executor and ai.enabled;
  select ce.id into e_id from atum_private.cloud_enrollments ce
    where ce.executor=p_executor and ce.controller=p_controller
      and ce.kind='company_ai' and ce.state='active' and ce.trust='trusted';
  select x.id into x_id from atum.matrix_executors x where x.id=p_executor and x.state='active'
    and x.expires_at>clock_timestamp();
  select m.matrix_user into ma_user from atum.matrix_agents m
    where m.owner=a_company and m.principal=a_agent;
  if a_company is null or a_agent is null or e_id is null or x_id is null or ma_user is null then
    raise exception 'matrix_denied';
  end if;
  select * into w from atum_private.company_workspaces where principal=a_company and retired_at is null;
  -- The room must be exactly the one ready channel binding for this company.
  if not exists(select 1 from atum_private.company_channel_rooms r
      join atum_private.company_channels c on c.company=r.company and c.id=r.channel
      where r.company=a_company and r.room=p_room and c.state='active') then
    raise exception 'matrix_denied';
  end if;
  select * into ch from atum_private.company_channels c
    join atum_private.company_channel_rooms r on r.company=c.company and r.channel=c.id
    where c.company=a_company and r.room=p_room and c.state='active';
  room_doc:=atum_private.company_channel_room_projection(a_company,ch.id);
  if w.principal is null or ch.id is null or room_doc->>'state'<>'ready'
    or room_doc->>'roomId'<>p_room then
    raise exception 'matrix_denied';
  end if;
  sender:=atum_private.company_verified_sender(a_company,ch.id,p_sender_user);
  if (sender->>'memberPrincipal')::uuid=a_agent or (sender->>'userId')=ma_user then
    raise exception 'matrix_denied';
  end if;
  return jsonb_build_object('schemaVersion',1,'companyId',a_company,'channelId',ch.id,'roomId',p_room,
    'senderPrincipal',(sender->>'memberPrincipal')::uuid,'senderMemberRef',sender->>'memberRef',
    'senderUserId',sender->>'userId','agentPrincipal',a_agent,'agentUserId',ma_user,
    'requesterMembershipEpoch',(sender->>'requesterMembershipEpoch')::bigint,
    'channelAdmissionGeneration',(sender->>'channelAdmissionGeneration')::bigint,
    'authorityGeneration',w.generation,'channelGeneration',ch.generation);
end $$;

-- Company board: the frozen evidence request may not name a room, so the room
-- itself is resolved by the platform. This read-only projection is the only
-- source of the room the Shell then verifies against Synapse.
create function atum.company_board_verified_room(
  p_controller uuid,p_credential_digest text,p_company uuid,p_channel uuid
) returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces;ch atum_private.company_channels;
  cp atum_private.company_board_channel_checkpoints;ai jsonb;ma atum.matrix_agents;
  ready text;v_scope text;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  select * into w from atum_private.company_workspaces where principal=p_company and retired_at is null;
  select * into ch from atum_private.company_channels
    where company=p_company and id=p_channel and state='active';
  ready:=atum_private.company_project_reader_ready_room(p_company,p_channel);
  ai:=atum_private.company_board_ai_binding(p_company);
  if w.principal is null or ch.id is null or ready is null
    or ai is null or ai->>'controller'<>p_controller::text
    or not coalesce((ai->>'enabled')::boolean,false) or ai->>'agent' is null then
    raise exception 'matrix_denied';
  end if;
  select * into ma from atum.matrix_agents
    where owner=p_company and principal=(ai->>'agent')::uuid;
  if ma.principal is null then raise exception 'matrix_denied'; end if;
  select * into cp from atum_private.company_board_channel_checkpoints
    where company=p_company and channel=p_channel;
  if cp.channel is null or cp.facts_stream_position<cp.observed_stream_position then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  v_scope:=ledger._fingerprint(jsonb_build_object('company',p_company,'channel',p_channel,
    'room',ready,'authority',w.generation,'channelGeneration',ch.generation));
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'channelId',p_channel,
    'roomId',ready,'agentPrincipal',(ai->>'agent')::uuid,'agentUserId',ma.matrix_user,
    'authorityGeneration',w.generation,'channelGeneration',ch.generation,
    'observedStreamPosition',cp.observed_stream_position,'factsStreamPosition',cp.facts_stream_position,
    'scopeDigest',v_scope);
end $$;

-- Company board sender facts: the Shell has now verified the event in that room,
-- so prove the sender's current membership/admission and return the exact facts
-- the frozen evidence object needs. The room is repeated to refuse a concurrent
-- rebind between the room read and the event read.
create function atum.company_board_verified_facts(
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

revoke all on function atum_private.company_verified_sender(uuid,uuid,text),
  atum.company_ai_verified_facts(uuid,text,uuid,text,text),
  atum.company_board_verified_room(uuid,text,uuid,uuid),
  atum.company_board_verified_facts(uuid,text,uuid,uuid,text,text,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
-- 0190 is production-held: ledger_operator exists only where 0190 applied, so
-- revoking from it must not make this file require the held migration.
do $$
begin
  if exists (select 1 from pg_roles where rolname='ledger_operator') then
    execute format('revoke all on function
      atum_private.company_verified_sender(uuid,uuid,text),
      atum.company_ai_verified_facts(uuid,text,uuid,text,text),
      atum.company_board_verified_room(uuid,text,uuid,uuid),
      atum.company_board_verified_facts(uuid,text,uuid,uuid,text,text,uuid)
      from %I','ledger_operator');
  end if;
end $$;
grant execute on function atum.company_ai_verified_facts(uuid,text,uuid,text,text),
  atum.company_board_verified_room(uuid,text,uuid,uuid),
  atum.company_board_verified_facts(uuid,text,uuid,uuid,text,text,uuid) to service_role;
commit;
