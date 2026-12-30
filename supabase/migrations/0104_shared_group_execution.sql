-- Shared discussion uses canonical participants, messages, addressed jobs,
-- paired devices and managed allowance evidence. No secondary identity store,
-- execution queue, private-memory reader or provider charging implementation.
-- New rooms only: historical rooms retain their immutable original contract.
alter table atum_private.group_runtime_settings add column shared_agents_enabled boolean not null default false;

alter table atum.assistants add column shared_device_id uuid references atum.device_installations(id),
 add column shared_model_alias text references atum.owner_managed_model_aliases(access_alias),
 add column shared_persona_digest text check(shared_persona_digest ~ '^[0-9a-f]{64}$'),
 add column shared_persona_revision bigint not null default 0 check(shared_persona_revision>=0);
alter table atum.conversation_participants add column assistant_id uuid references atum.assistants(id);
alter table atum.conversation_participants drop constraint conversation_participants_check,
 drop constraint conversation_participants_conversation_id_user_id_specialis_key,
 add constraint participant_identity check (
  (participant_type='user' and user_id is not null and specialist is null and assistant_id is null) or
  (participant_type='specialist' and user_id is null and specialist is not null and assistant_id is null) or
  (participant_type='assistant' and user_id is null and specialist is null and assistant_id is not null)),
 add unique nulls not distinct(conversation_id,user_id,specialist,assistant_id);
alter table atum.addressed_turn_jobs drop constraint addressed_turn_jobs_context_policy_check,
 add constraint addressed_turn_jobs_context_policy_check check(context_policy in ('addressed_only','shared_group')),
 add column execution_venue text not null default 'hosted' check(execution_venue in ('hosted','owner_device','shared_app')),
 add column execution_binding jsonb check(execution_binding is null or not execution_binding ? 'persona'),
 add column shared_context_digest text,
 add column shared_reservation_id uuid references atum.owner_managed_reservations(id),
 add column shared_credential_id uuid references atum.device_credentials(id);
create unique index addressed_shared_reservation on atum.addressed_turn_jobs(shared_reservation_id) where shared_reservation_id is not null;
-- Keep group origin on the existing financial record after a source/job cascade.
-- Deliberately not a cascading FK: this is retained billing provenance, not a job.
alter table atum.owner_managed_reservations add column shared_job_id uuid;
create unique index reservation_shared_job on atum.owner_managed_reservations(shared_job_id) where shared_job_id is not null;


create or replace function atum.ensure_specialist_conversation(
  owner_id uuid,
  specialist_id text,
  specialist_name text
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  result_id uuid;
  owner_name text;
begin
  if nullif(trim(specialist_id), '') is null then
    raise exception 'specialist id is required';
  end if;

  insert into atum.conversations (user_id, specialist, kind)
  values (owner_id, lower(trim(specialist_id)), 'specialist')
  on conflict (user_id, specialist) where specialist is not null do nothing
  returning id into result_id;

  if result_id is null then
    select id into result_id
    from atum.conversations
    where user_id = owner_id
      and specialist = lower(trim(specialist_id));
  end if;

  select display_name into owner_name
  from atum.handles
  where user_id = owner_id;

  insert into atum.conversation_participants
    (conversation_id, participant_type, user_id, display_name)
  values (result_id, 'user', owner_id, owner_name)
  on conflict (conversation_id, user_id, specialist, assistant_id) do nothing;

  insert into atum.conversation_participants
    (conversation_id, participant_type, specialist, display_name)
  values (result_id, 'specialist', lower(trim(specialist_id)), specialist_name)
  on conflict (conversation_id, user_id, specialist, assistant_id) do nothing;

  return result_id;
end;
$$;

create or replace function atum.enforce_group_participant_shape()
returns trigger language plpgsql security definer set search_path = '' as $$
declare room_kind atum.conversation_kind;
begin
  if tg_op = 'UPDATE' and exists(select 1 from atum.conversations c
      where c.id in (new.conversation_id,old.conversation_id) and c.kind = 'group')
      and (new.conversation_id, new.participant_type, new.user_id, new.specialist, new.assistant_id)
      is distinct from (old.conversation_id, old.participant_type, old.user_id, old.specialist, old.assistant_id) then
    raise exception 'membership_identity_immutable' using errcode = '42501';
  end if;
  select kind into room_kind from atum.conversations where id = new.conversation_id;
  if room_kind <> 'group' and (new.role <> 'member' or new.left_at is not null or new.membership_epoch <> 1) then
    raise exception 'invalid_non_group_membership' using errcode = '23514';
  end if;
  if new.role = 'owner' and new.participant_type <> 'user' then
    raise exception 'group_owner_must_be_human' using errcode = '23514';
  end if;
  if tg_op = 'INSERT' then
    new.membership_epoch := 1;
  elsif new.left_at is distinct from old.left_at then
    new.membership_epoch := old.membership_epoch + 1;
  else
    new.membership_epoch := old.membership_epoch;
  end if;
  return new;
end; $$;

alter table atum.conversations add column last_shared_order bigint not null default 0
 check(last_shared_order>=0),
 add constraint shared_group_only check(context_mode<>'shared_group' or kind='group');
alter table atum.messages add column shared_order bigint;
create unique index messages_shared_order_idx
 on atum.messages(conversation_id,shared_order) where shared_order is not null;

create function atum_private.shared_message_order() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 if tg_op='UPDATE' then
  if new.shared_order is distinct from old.shared_order
   or (old.shared_order is not null and (new.id,new.conversation_id) is distinct from (old.id,old.conversation_id)) then
   raise exception 'message_order_immutable' using errcode='42501';
  end if;
 elsif exists(select 1 from atum.conversations where id=new.conversation_id and context_mode='shared_group') then
  -- Held through commit: another writer cannot allocate an earlier visible order.
  if not atum_private.try_lock_group_conversation(new.conversation_id) then
   raise exception 'temporarily_unavailable' using errcode='40001';
  end if;
  update atum.conversations set last_shared_order=last_shared_order+1
   where id=new.conversation_id returning last_shared_order into new.shared_order;
 else
  new.shared_order:=null;
 end if;
 return new;
end $$;
-- Allocation uses the same nonblocking room boundary as message safety.
create trigger messages_shared_append_order before insert or update on atum.messages
 for each row execute function atum_private.shared_message_order();

create or replace function atum.enforce_message_safety()
returns trigger language plpgsql security definer set search_path='' as $$
declare advisory atum.private_advisory_turn_jobs%rowtype; addressed atum.addressed_turn_jobs%rowtype;
  sender_user_id uuid; peer_user_ids uuid[]; peer_user_id uuid; target_mode atum.conversation_mode;
  user_participant_count integer; specialist_participant_count integer; anonymous_settings_count integer;
begin
  if atum.is_private_advisory_conversation(new.conversation_id) and tg_op='INSERT' then
    if not atum_private.try_lock_group_conversation(new.conversation_id) then
      raise exception 'temporarily_unavailable' using errcode='40001'; end if;
    if new.forwarded_from_message_id is not null or new.kind<>'text' or new.payload is not null then raise exception 'group_media_unavailable' using errcode='55000'; end if;
    if new.sender_type='user' then perform atum_private.private_advisory_assert_owner(new.sender_id::uuid,new.conversation_id); return new; end if;
    select * into advisory from atum.private_advisory_turn_jobs j where j.id::text=new.metadata->>'private_advisory_job_id'
      and j.conversation_id=new.conversation_id and j.status='running' and j.lease_token is not null and j.lease_expires_at>clock_timestamp()
      and j.target_type=new.sender_type::text and coalesce(j.specialist_id,j.assistant_id::text)=new.sender_id and j.source_message_id=new.reply_to_message_id;
    if not found then raise exception 'private_advisory_delivery_unavailable' using errcode='55000'; end if;
    return new;
  end if;
  if atum.is_group_conversation(new.conversation_id) and tg_op='INSERT' then
    if not atum_private.try_lock_group_conversation(new.conversation_id) then
      raise exception 'temporarily_unavailable' using errcode='40001'; end if;
    if new.forwarded_from_message_id is not null or new.kind<>'text' or new.payload is not null then raise exception 'group_media_unavailable' using errcode='55000'; end if;
    if new.sender_type='user' then perform atum.group_assert_writable(new.sender_id::uuid,new.conversation_id); return new; end if;
    select * into addressed from atum.addressed_turn_jobs j where j.id::text=new.metadata->>'addressed_job_id' and j.conversation_id=new.conversation_id and j.status='processing'
      and j.lease_token is not null and j.lease_expires_at>clock_timestamp() and j.actor_membership_epoch is not null and j.target_type=new.sender_type::text
      and coalesce(j.assistant_id::text,j.specialist_id)=new.sender_id and j.source_message_id=new.reply_to_message_id;
    if not found or not atum_private.addressed_job_valid(addressed) then raise exception 'group_target_delivery_unavailable' using errcode='55000'; end if;
    return new;
  end if;
  if new.forwarded_from_message_id is not null and exists(select 1 from atum.messages m where m.id=new.forwarded_from_message_id and atum.is_group_conversation(m.conversation_id)) then raise exception 'group_forward_unavailable' using errcode='55000'; end if;
  select mode into target_mode from atum.conversations where id=new.conversation_id;
  if target_mode is null then raise exception 'conversation not found' using errcode='23503'; end if;
  if tg_op='UPDATE' and target_mode='normal' then return new; end if;
  if target_mode='anonymous' and new.sender_type<>'user' then raise exception 'anonymous conversations do not allow AI or specialist messages' using errcode='22023'; end if;
  if new.sender_type<>'user' then return new; end if;
  if new.sender_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' then raise exception 'invalid user sender' using errcode='22023'; end if;
  sender_user_id:=new.sender_id::uuid;
  if not exists(select 1 from atum.conversation_participants p where p.conversation_id=new.conversation_id and p.participant_type='user' and p.user_id=sender_user_id) then raise exception 'message sender is not a participant' using errcode='42501'; end if;
  select coalesce(array_agg(p.user_id order by p.user_id),'{}'::uuid[]) into peer_user_ids from atum.conversation_participants p where p.conversation_id=new.conversation_id and p.participant_type='user' and p.user_id<>sender_user_id;
  foreach peer_user_id in array peer_user_ids loop perform pg_advisory_xact_lock(hashtextextended(least(sender_user_id::text,peer_user_id::text)||':'||greatest(sender_user_id::text,peer_user_id::text),0)); end loop;
  if atum.conversation_has_block(new.conversation_id,sender_user_id) then raise exception 'interaction_blocked' using errcode='P0001'; end if;
  if new.forwarded_from_message_id is not null and exists(select 1 from atum.messages m join atum.conversations c on c.id=m.conversation_id where m.id=new.forwarded_from_message_id and c.mode='anonymous') then raise exception 'anonymous messages cannot leave their conversation' using errcode='22023'; end if;
  if target_mode='anonymous' then
    select count(*) filter(where p.participant_type='user'),count(*) filter(where p.participant_type='specialist') into user_participant_count,specialist_participant_count from atum.conversation_participants p where p.conversation_id=new.conversation_id;
    select count(*) into anonymous_settings_count from atum.conversation_participant_settings s where s.conversation_id=new.conversation_id and s.anon_key is not null;
    if user_participant_count<>2 or specialist_participant_count<>0 or anonymous_settings_count<>2 or new.kind<>'text' or new.payload is not null or new.forwarded_from_message_id is not null or coalesce(new.metadata,'{}'::jsonb)-'client_message_id'-'locale'<>'{}'::jsonb then raise exception 'invalid anonymous message' using errcode='22023'; end if;
  end if;
  return new;
end; $$;

create or replace function atum.enforce_conversation_kind()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if tg_op='INSERT' then
    if new.kind is null then new.kind:=case when new.specialist is null then 'direct'::atum.conversation_kind else 'specialist'::atum.conversation_kind end; end if;
    if new.kind='group' and new.context_mode in ('ordinary','shared_group') and not coalesce((select creation_enabled from atum_private.group_runtime_settings where singleton),false) then
      raise exception 'group_creation_disabled' using errcode='55000';
    end if;
    if new.kind='group' and new.context_mode='private_advisory' and not coalesce((select enabled from atum_private.private_advisory_runtime_settings where singleton),false) then
      raise exception 'private_advisory_disabled' using errcode='55000';
    end if;
  elsif old.kind is not null and new.kind is distinct from old.kind then
    raise exception 'conversation_kind_immutable' using errcode='42501';
  elsif new.context_mode is distinct from old.context_mode then
    raise exception 'conversation_mode_immutable' using errcode='42501';
  end if;
  -- Preserve the established group-owner deletion path: FK retirement sets the
  -- legacy creator reference to NULL, while reassignment remains immutable.
  if new.kind='group' and tg_op='UPDATE' and new.user_id is distinct from old.user_id and new.user_id is not null then
    raise exception 'conversation_creator_immutable' using errcode='42501';
  end if;
  return new;
end; $$;

create or replace function atum.rotate_device_credential(
  target_credential_digest bytea,target_idempotency_key_digest bytea,target_new_credential_digest bytea,
  target_new_credential_envelope text,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare current_credential atum.device_credentials%rowtype; active_credential atum.device_credentials%rowtype;
  installation atum.device_installations%rowtype; rotated_time timestamptz:=now();
begin
  if octet_length(target_credential_digest)<>32 or octet_length(target_idempotency_key_digest)<>32
     or octet_length(target_new_credential_digest)<>32 or target_credential_digest=target_new_credential_digest
     or target_new_credential_envelope is null or octet_length(target_new_credential_envelope) not between 1 and 1024 then
    raise exception 'invalid_credential_rotation' using errcode='22023';
  end if;
  update atum.device_credentials set
    pending_rotation_key_digest=null,pending_credential_digest=null,pending_credential_envelope=null
    where installation_id=(select candidate.installation_id from atum.device_credentials candidate
        where candidate.credential_digest=target_credential_digest limit 1)
      and pending_rotation_key_digest is not null
      and state='rotated' and rotated_at<=rotated_time-interval '5 minutes';
  select credential.* into current_credential from atum.device_credentials credential
    join atum.device_installations candidate on candidate.id=credential.installation_id
    where credential.credential_digest=target_credential_digest
      and credential.expires_at>rotated_time
      and candidate.user_id=any(coalesce(target_owner_user_ids,array[]::uuid[]))
      and candidate.state in ('paired','online')
      and (credential.state='active' or (credential.state='rotated' and credential.rotated_at>rotated_time-interval '5 minutes'))
    for update of credential;
  if current_credential.id is null then raise exception 'device_unauthorized' using errcode='28000'; end if;
  select * into installation from atum.device_installations where id=current_credential.installation_id for update;
  select * into active_credential from atum.device_credentials
    where installation_id=installation.id and state='active' for update;
  if current_credential.state='rotated' then
    if current_credential.pending_rotation_key_digest is null then
      raise exception 'device_unauthorized' using errcode='28000';
    end if;
    if current_credential.pending_rotation_key_digest=target_idempotency_key_digest
       and current_credential.pending_credential_digest=active_credential.credential_digest then
      return jsonb_build_object('installation_id',installation.id,'credential_expires_at',active_credential.expires_at,
        'rotated_grace_expires_at',current_credential.rotated_at+interval '5 minutes','replayed',true,
        'pending_credential_digest',current_credential.pending_credential_digest,
        'credential_envelope',current_credential.pending_credential_envelope);
    end if;
    update atum.device_credentials set state='revoked',revoked_at=rotated_time
      where installation_id=installation.id and state in ('active','rotated');
    update atum.device_installations set state='revoked',revoked_at=rotated_time,updated_at=rotated_time
      where id=installation.id;
    delete from atum.device_presence where installation_id=installation.id;
    insert into atum.device_audit_events(installation_id,user_id,event_type,details)
      values(installation.id,installation.user_id,'revoked',jsonb_build_object('reason','credential_rotation_conflict'));
    return jsonb_build_object('error','credential_rotation_conflict');
  end if;
  update atum.device_credentials set state='rotated',rotated_at=rotated_time,
    pending_rotation_key_digest=target_idempotency_key_digest,
    pending_credential_digest=target_new_credential_digest,
    pending_credential_envelope=target_new_credential_envelope
    where id=current_credential.id returning * into current_credential;
  insert into atum.device_credentials(installation_id,credential_digest,expires_at,scopes)
    values(installation.id,target_new_credential_digest,
      least(rotated_time+interval '7 days',installation.paired_at+interval '30 days'),current_credential.scopes) returning * into active_credential;
  insert into atum.device_audit_events(installation_id,user_id,event_type)
    values(installation.id,installation.user_id,'credential_rotated');
  return jsonb_build_object('installation_id',installation.id,'credential_expires_at',active_credential.expires_at,
    'rotated_grace_expires_at',rotated_time+interval '5 minutes','replayed',false,
    'pending_credential_digest',current_credential.pending_credential_digest,
    'credential_envelope',current_credential.pending_credential_envelope);
end; $$;

-- An authenticated owner enables this computer explicitly. Reuse pairing,
-- rotation, presence and revocation. This grant cannot execute personal actions.
create function atum.register_shared_group_device(actor uuid,nonce_digest bytea,credential_digest bytea,
 code_digest bytea,device_name text,client_version text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
 perform atum.group_assert_actor(actor);
 if not coalesce((select shared_agents_enabled from atum_private.group_runtime_settings where singleton),false) then
  raise exception 'feature_unavailable' using errcode='55000'; end if;
 perform atum.issue_device_pairing(actor,device_name,code_digest);
 result:=atum.exchange_device_pairing(code_digest,nonce_digest,credential_digest,device_name,client_version,'','',nonce_digest,array[actor]);
 if result ? 'error' then raise exception 'device_unauthorized' using errcode='42501'; end if;
 update atum.device_credentials c set scopes=array['shared_group','heartbeat']
  where c.credential_digest=register_shared_group_device.credential_digest and c.state='active';
 return result;
end $$;

create function atum_private.shared_device(actor uuid,credential bytea,require_presence boolean default true) returns uuid
language plpgsql stable security definer set search_path='' as $$
declare device uuid;
begin
 device:=atum.resolve_device_installation(credential,'shared_group',array[actor]);
 if device is null then raise exception 'device_unauthorized' using errcode='42501'; end if;
 if require_presence and not exists(select 1 from atum.device_presence where installation_id=device
  and expires_at>clock_timestamp() and presence in ('online','running')) then
  raise exception 'assistant_offline' using errcode='55000'; end if;
 return device;
end $$;

create function atum.bind_shared_group_agent(actor uuid,credential bytea,target uuid,profile_identity uuid,
 model_alias text,persona_digest text,persona_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare device uuid; a atum.assistants%rowtype;
begin
 perform atum.group_assert_actor(actor);
 device:=atum_private.shared_device(actor,credential,false);
 select * into a from atum.assistants where id=target and owner_user_id=actor and identity_id=profile_identity and status='active' for update;
 if not found then raise exception 'assistant_not_owned' using errcode='42501'; end if;
 if persona_digest is null or persona_digest !~ '^[0-9a-f]{64}$' or persona_revision is null or persona_revision<1
  or not exists(select 1 from atum.owner_managed_model_aliases where access_alias=model_alias) then
  raise exception 'invalid_request' using errcode='22023'; end if;
 -- Separate devices have separate local approval counters. Changing the device
 -- is explicit owner consent and invalidates already stamped jobs.
 if a.shared_device_id=device and persona_revision<a.shared_persona_revision then
  raise exception 'stale_persona' using errcode='22023'; end if;
 if a.shared_device_id=device and persona_revision=a.shared_persona_revision
  and persona_digest is distinct from a.shared_persona_digest then
  raise exception 'stale_persona' using errcode='22023'; end if;
 update atum.assistants set shared_device_id=device,shared_model_alias=model_alias,
  shared_persona_digest=persona_digest,shared_persona_revision=persona_revision where id=target;
 return jsonb_build_object('assistant_id',target,'device_id',device,'persona_digest',persona_digest,'persona_revision',persona_revision);
end $$;

create function atum.unbind_shared_group_agent(actor uuid,credential bytea,target uuid) returns void
language plpgsql security definer set search_path='' as $$
declare device uuid;
begin
 device:=atum_private.shared_device(actor,credential,false);
 update atum.assistants set shared_persona_digest=null
  where id=target and owner_user_id=actor and shared_device_id=device;
end $$;

create function atum.shared_group_agent_availability(actor uuid,target uuid) returns text
language sql stable security definer set search_path='' as $$
 select case when a.owner_user_id is distinct from actor then 'assistant_not_owned'
  when a.status<>'active' or a.identity_id is null then 'assistant_requires_update'
  when a.shared_persona_digest is null or a.shared_persona_revision<1 or a.shared_device_id is null then 'assistant_not_approved'
  when not exists(select 1 from atum.device_installations d join atum.device_presence p on p.installation_id=d.id
   where d.id=a.shared_device_id and d.user_id=actor and d.state in ('paired','online') and p.expires_at>clock_timestamp()
    and p.presence in ('online','running') and exists(select 1 from atum.device_credentials c
     where c.installation_id=d.id and c.state='active' and c.expires_at>clock_timestamp() and 'shared_group'=any(c.scopes)))
   then 'assistant_offline' else 'available' end
 from atum.assistants a where a.id=target;
$$;

create function atum.shared_group_agent_json(actor uuid,target uuid,member_epoch bigint default 1) returns jsonb
language sql stable security definer set search_path='' as $$
 select jsonb_strip_nulls(jsonb_build_object('assistant_id',a.id,'display_name',a.display_name,'avatar',a.avatar,
  'avatar_url',a.avatar_url,'owner_user_id',a.owner_user_id,'owner_display_name',h.display_name,
  'membership_epoch',member_epoch,'availability',atum.shared_group_agent_availability(actor,a.id)))
 from atum.assistants a left join atum.handles h on h.user_id=a.owner_user_id where a.id=target;
$$;

create function atum.desktop_shared_group_capabilities(actor uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
 perform atum.group_assert_actor(actor);
 return jsonb_build_object('contract','atum.group-shared-agents/1',
  'enabled',coalesce((select shared_agents_enabled and creation_enabled and addressing_enabled from atum_private.group_runtime_settings where singleton),false),
  'assistant_member_limit',4,'own_assistant_only',true,'assistant_catalog',
  coalesce((select jsonb_agg(atum.shared_group_agent_json(actor,a.id) order by a.display_name,a.id)
   from atum.assistants a where a.owner_user_id=actor and a.status='active'),'[]'));
end $$;

create function atum.mutate_shared_group_agent(actor uuid,room_id uuid,target uuid,operation_id uuid,adding boolean) returns jsonb
language plpgsql security definer set search_path='' as $$
declare replay jsonb; request_body jsonb; a atum.assistants%rowtype; member_id uuid; event_id uuid; event_kind text;
begin
 request_body:=jsonb_build_object('conversation_id',room_id,'assistant_id',target,'adding',adding);
 replay:=atum.group_operation_replay(actor,operation_id,'shared_agent',request_body);
 if replay is not null then return replay; end if;
 perform atum.lock_group_conversation(room_id);
 perform atum.group_assert_owner(actor,room_id);
 if not exists(select 1 from atum.conversations where id=room_id and context_mode='shared_group' and retired_at is null) then
  raise exception 'forbidden' using errcode='42501'; end if;
 select * into a from atum.assistants where id=target and owner_user_id=actor and status='active' for share nowait;
 if a.id is null then raise exception 'assistant_not_owned' using errcode='42501'; end if;
 event_kind:=case when adding then 'member_added' else 'member_removed' end;
 if adding then
  if a.shared_persona_digest is null then raise exception 'assistant_not_approved' using errcode='42501'; end if;
  if not exists(select 1 from atum.conversation_participants where conversation_id=room_id and assistant_id=target and left_at is null)
   and (select count(*) from atum.conversation_participants where conversation_id=room_id and participant_type='assistant' and left_at is null)>=4 then
   raise exception 'group_member_limit' using errcode='22023'; end if;
  insert into atum.conversation_participants(conversation_id,participant_type,assistant_id,display_name)
   values(room_id,'assistant',target,a.display_name) on conflict(conversation_id,user_id,specialist,assistant_id)
   do update set left_at=null where atum.conversation_participants.left_at is not null returning id into member_id;
 else
  update atum.conversation_participants set left_at=clock_timestamp() where conversation_id=room_id and assistant_id=target and left_at is null returning id into member_id;
 end if;
 if member_id is not null then
  insert into atum.conversation_membership_events(conversation_id,actor_user_id,kind,identity_snapshot)
   values(room_id,actor,event_kind,jsonb_build_object('kind','assistant','id',target,'display_name',a.display_name,
    'owner_user_id',actor,'owner_display_name',(select display_name from atum.handles where user_id=actor),'avatar_url',a.avatar_url)) returning id into event_id;
 end if;
 return atum.group_operation_commit(actor,operation_id,'shared_agent',request_body,
  jsonb_build_object('conversation_id',room_id,'event_id',event_id,'replayed',false));
exception when lock_not_available then raise exception 'temporarily_unavailable' using errcode='40001';
end $$;

create function atum_private.create_group_conversation(actor_user_id uuid, requested_title text, member_user_ids uuid[], client_operation_id uuid, requested_context atum.conversation_context_mode)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare request_body jsonb; replay jsonb; conversation_id uuid; member_id uuid; event_id uuid; members uuid[]; pair_key text;
begin
  if requested_context not in ('ordinary','shared_group') then raise exception 'invalid_request' using errcode='22023'; end if;
  if requested_title is null or char_length(btrim(requested_title)) not between 1 and 80
    or member_user_ids is null or cardinality(member_user_ids) not between 1 and 31
    or array_position(member_user_ids, null) is not null or actor_user_id = any(member_user_ids) then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  select array_agg(distinct member order by member) into members from unnest(member_user_ids) member;
  if cardinality(members) <> cardinality(member_user_ids) then raise exception 'invalid_request' using errcode = '22023'; end if;
  -- Acquire every human FK lock in one order before creating the room.
  for member_id in select u from unnest(members || actor_user_id) u order by u loop
    perform atum.group_assert_actor(member_id);
  end loop;
  request_body := jsonb_build_object('title', btrim(requested_title), 'members', members)||case when requested_context='shared_group' then jsonb_build_object('context_mode','shared_group') else '{}'::jsonb end;
  replay := atum.group_operation_replay(actor_user_id, client_operation_id, 'create_group', request_body);
  if replay is not null then return replay; end if;
  if not coalesce((select creation_enabled from atum_private.group_runtime_settings where singleton), false) then
    raise exception 'group_creation_disabled' using errcode = '55000';
  end if;
  insert into atum.conversations(user_id, kind, title,context_mode) values(actor_user_id, 'group', btrim(requested_title),requested_context) returning id into conversation_id;
  perform atum.lock_group_conversation(conversation_id);
  insert into atum.conversation_participants(conversation_id, participant_type, user_id, display_name, role)
    select conversation_id, 'user', actor_user_id, h.display_name, 'owner' from atum.handles h where h.user_id = actor_user_id;
  -- Prelock the whole admission set, not one member's pairs at a time.
  for pair_key in select a::text || ':' || b::text
    from unnest(members || actor_user_id) a cross join unnest(members || actor_user_id) b
    where a < b order by 1 loop
    perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(pair_key, 0));
  end loop;
  foreach member_id in array members loop
    perform atum.group_admit_human(actor_user_id, conversation_id, member_id);
    insert into atum.conversation_participants(conversation_id, participant_type, user_id, display_name)
      select conversation_id, 'user', member_id, h.display_name from atum.handles h where h.user_id = member_id;
  end loop;
  event_id := atum.group_record_event(conversation_id, actor_user_id, actor_user_id, 'created');
  return atum.group_operation_commit(actor_user_id, client_operation_id, 'create_group', request_body,
    jsonb_build_object('conversation_id', conversation_id, 'event_id', event_id, 'replayed', false));
end; $$;
create or replace function atum.create_group_conversation(actor_user_id uuid,requested_title text,member_user_ids uuid[],client_operation_id uuid)
returns jsonb language sql security definer set search_path='' as $$
 select atum_private.create_group_conversation(actor_user_id,requested_title,member_user_ids,client_operation_id,'ordinary');
$$;

create function atum_private.stamp_shared_execution() returns trigger language plpgsql security definer set search_path='' as $$
declare a atum.assistants%rowtype; room atum.conversations%rowtype; member_epoch bigint;
begin
 if tg_op='UPDATE' then
  if (new.execution_binding,new.execution_venue,new.context_policy) is distinct from (old.execution_binding,old.execution_venue,old.context_policy) then
   raise exception 'execution_binding_immutable' using errcode='42501'; end if;
  return new;
 end if;
 select * into room from atum.conversations where id=new.conversation_id;
 new.execution_venue:='hosted'; new.execution_binding:=null;
 if not (room.context_mode='shared_group') then return new; end if;
 new.context_policy:='shared_group';
 if new.target_type='assistant' then
  select * into a from atum.assistants where id=new.assistant_id and owner_user_id=new.user_id and status='active';
  select membership_epoch into member_epoch from atum.conversation_participants where conversation_id=new.conversation_id
   and participant_type='assistant' and assistant_id=a.id and left_at is null;
  if a.id is null or a.identity_id is null or a.shared_device_id is null or a.shared_model_alias is null
   or a.shared_persona_digest is null or a.shared_persona_revision<1 or member_epoch is null then
   new.execution_venue:='owner_device'; new.status:='dead_lettered'; new.last_error_code:='assistant_not_approved'; return new; end if;
  if not exists(select 1 from atum.device_installations where id=a.shared_device_id and user_id=new.user_id and state in ('paired','online')) then
   new.execution_venue:='owner_device'; new.status:='dead_lettered'; new.last_error_code:='assistant_not_approved'; return new; end if;
  new.execution_venue:='owner_device';
  new.execution_binding:=jsonb_build_object('owner',new.user_id,'payer',new.user_id,'assistant',a.id,
   'profile_identity',a.identity_id,'device',a.shared_device_id,'model_alias',a.shared_model_alias,
   'persona_digest',a.shared_persona_digest,'persona_revision',a.shared_persona_revision,'revision',a.lifecycle_revision,'membership_epoch',member_epoch,'group_revision',room.group_revision);
  if not exists(select 1 from atum.device_presence where installation_id=a.shared_device_id and expires_at>clock_timestamp() and presence in ('online','running')) then
   new.status:='dead_lettered'; new.last_error_code:='assistant_offline'; end if;
 else
  new.execution_venue:='shared_app';
  if not exists(select 1 from atum.apps where id=new.app_id and room_context_profile='atum.turn-room/2') then new.status:='dead_lettered'; new.last_error_code:='specialist_room_unsupported'; end if;
  new.execution_binding:=jsonb_build_object('requester',new.user_id,'app',new.specialist_id,
   'installation',new.invocation_installation_id,'link_epoch',new.invocation_link_epoch,'group_revision',room.group_revision);
 end if;
 return new;
end $$;
create trigger shared_execution_stamp before insert or update on atum.addressed_turn_jobs
 for each row execute function atum_private.stamp_shared_execution();


alter table atum.apps drop constraint apps_room_context_profile_check,
 add constraint apps_room_context_profile_check check(room_context_profile is null or room_context_profile in ('atum.turn-room/1','atum.turn-room/2'));
alter table atum.addressed_turn_jobs drop constraint addressed_room_reply_shape,
 add constraint addressed_room_reply_shape check(
  (invocation_kind='mention' and reply_target_message_id is null and reply_target_version is null)
  or (invocation_kind='reply' and (target_type='specialist' or (target_type='assistant' and context_policy='shared_group'))
    and reply_target_message_id is not null and reply_target_version>=1));

create or replace function atum.group_specialist_availability(actor_user_id uuid, target_specialist text)
returns text language plpgsql stable security definer set search_path = '' as $$
declare app atum.apps%rowtype; link_state jsonb; resolved_state text;
begin
  select * into app from atum.apps
    where slug = lower(btrim(target_specialist)) and slug not in ('troly', 'legacy');
  if not found then
    raise exception 'specialist_not_registered' using errcode = 'P0001';
  end if;
  if app.status<>'active' or coalesce(app.room_context_profile,'') not in ('atum.turn-room/1','atum.turn-room/2') then
    return 'specialist_room_unsupported';
  end if;
  link_state := atum_private.app_link_state(actor_user_id, app.id);
  resolved_state := link_state ->> 'state';
  if resolved_state = 'linked' then return 'available'; end if;
  if resolved_state in ('never_linked', 'unlinked')
    or (resolved_state = 'unavailable' and link_state ->> 'reason' = 'membership_inactive') then
    return 'specialist_not_linked';
  end if;
  raise exception 'specialist_link_state_invalid' using errcode = 'P0001',
    detail = coalesce(link_state ->> 'reason', resolved_state, 'missing_state');
end; $$;
create or replace function atum_private.enqueue_room_addressed_message(
  actor_user_id uuid,target_conversation_id uuid,target_message_id uuid,target_content text,
  target_locale text,target_mentions jsonb,target_reply_to_message_id uuid,target_quoted_message jsonb,shared_negotiated boolean
) returns jsonb language plpgsql security definer set search_path='' as $$
declare source atum.messages%rowtype; assistant atum.assistants%rowtype; app atum.apps%rowtype;
  replied atum.messages%rowtype; quoted atum.messages%rowtype; item jsonb; items jsonb:='[]'::jsonb;
  selected jsonb:='{}'::jsonb; entry jsonb; fingerprint text; start_pos integer; end_pos integer;
  previous_end integer:=0; revision integer; token text; target_id text; target_type text;
  shared boolean; actor_epoch bigint; member_epoch bigint; link_state jsonb; availability text; rate_allowed boolean;
begin
  if actor_user_id is null or target_message_id is null or target_conversation_id is null
    or target_content is null or char_length(btrim(target_content)) not between 1 and 20000
    or target_locale is null or target_locale not in ('vi','en') then
    raise exception 'invalid_mention' using errcode='22023';
  end if;
  if not atum.is_group_conversation(target_conversation_id) then raise exception 'forbidden' using errcode='42501'; end if;
  perform atum.lock_group_conversation(target_conversation_id);
  perform atum.group_assert_writable(actor_user_id,target_conversation_id);
  select context_mode='shared_group' into shared from atum.conversations where id=target_conversation_id;
  if target_mentions is not null then
    if jsonb_typeof(target_mentions) is distinct from 'object'
      or target_mentions->>'contract' is distinct from 'atum.addressed-mentions/1'
      or jsonb_typeof(target_mentions->'targets') is distinct from 'array'
      or (select count(*) from jsonb_object_keys(target_mentions))<>2 then
      raise exception 'invalid_mention' using errcode='22023';
    end if;
    items:=target_mentions->'targets';
    if jsonb_array_length(items) not between 1 and 8 then raise exception 'invalid_mention' using errcode='22023'; end if;
  end if;
  fingerprint:=encode(extensions.digest(jsonb_build_object('content',btrim(target_content),'locale',target_locale,
    'mentions',target_mentions,'reply_to_message_id',target_reply_to_message_id,'quoted_message',target_quoted_message)::text,'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended('desktop-message:'||actor_user_id::text||':'||
    target_conversation_id::text||':'||target_message_id::text,0));
  select * into source from atum.messages m where m.id=target_message_id or
    (m.conversation_id=target_conversation_id and m.sender_type='user' and m.sender_id=actor_user_id::text
      and m.client_message_id=target_message_id) for update;
  if found then
    if source.sender_type<>'user' or source.sender_id<>actor_user_id::text or source.conversation_id<>target_conversation_id
      or source.request_fingerprint is distinct from fingerprint then
      raise exception 'message_idempotency_conflict' using errcode='23505';
    end if;
    return jsonb_build_object('message',atum.desktop_message_json(source.id),'replayed',true);
  end if;
  if target_reply_to_message_id is not null then
    select * into replied from atum.messages where id=target_reply_to_message_id
      and conversation_id=target_conversation_id;
    if not found then raise exception 'invalid_mention' using errcode='22023'; end if;
    -- An ordinary human reply keeps G2 semantics, including a recalled human
    -- target. A recalled non-human message cannot confer invocation authority.
    if replied.sender_type<>'user' and replied.recalled_at is not null then
      raise exception 'invalid_mention' using errcode='22023';
    end if;
    if replied.sender_type='specialist' or (shared and replied.sender_type='assistant') then
      selected:=jsonb_build_object(replied.sender_type::text||':'||replied.sender_id,
        jsonb_build_object('type',replied.sender_type,'id',replied.sender_id,'kind','reply'));
    end if;
  end if;
  if target_quoted_message is not null then
    if jsonb_typeof(target_quoted_message) is distinct from 'object'
      or (select count(*) from jsonb_object_keys(target_quoted_message))<>2
      or coalesce(target_quoted_message->>'message_id','') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
      or jsonb_typeof(target_quoted_message->'source_version') is distinct from 'number'
      or coalesce(target_quoted_message->>'source_version','') !~ '^[1-9][0-9]{0,8}$' then
      raise exception 'invalid_quote' using errcode='22023';
    end if;
    select * into quoted from atum.messages where id=(target_quoted_message->>'message_id')::uuid
      and conversation_id=target_conversation_id and recalled_at is null
      and version=(target_quoted_message->>'source_version')::integer;
    if not found or char_length(quoted.content) not between 1 and 4000 then
      raise exception 'invalid_quote' using errcode='22023';
    end if;
  end if;
  for item in select value from jsonb_array_elements(items) loop
    if jsonb_typeof(item) is distinct from 'object' or (select count(*) from jsonb_object_keys(item))<>4
      or jsonb_typeof(item->'target') is distinct from 'object' or (select count(*) from jsonb_object_keys(item->'target'))<>2
      or coalesce(item->'target'->>'type','') not in ('assistant','specialist')
      or jsonb_typeof(item->'target'->'id') is distinct from 'string' then
      raise exception 'unsupported_target' using errcode='22023';
    end if;
    target_id:=item->'target'->>'id'; target_type:=item->'target'->>'type';
    if (target_type='assistant' and target_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')
      or (target_type='specialist' and target_id !~ '^[a-z0-9]+(-[a-z0-9]+)*$')
      or jsonb_typeof(item->'revision') is distinct from 'number'
      or jsonb_typeof(item->'start_offset') is distinct from 'number' or jsonb_typeof(item->'end_offset') is distinct from 'number'
      or coalesce(item->>'revision','') !~ '^[1-9][0-9]{0,8}$'
      or coalesce(item->>'start_offset','') !~ '^[0-9]{1,5}$' or coalesce(item->>'end_offset','') !~ '^[0-9]{1,5}$' then
      raise exception 'invalid_mention' using errcode='22023';
    end if;
    if target_type='assistant' then target_id:=(target_id::uuid)::text; end if;
    selected:=selected||jsonb_build_object(target_type||':'||target_id,
      jsonb_build_object('type',target_type,'id',target_id,'kind','mention','revision',(item->>'revision')::integer));
  end loop;
  if (select count(*) from jsonb_object_keys(selected))>8 then raise exception 'invalid_mention' using errcode='22023'; end if;
  if selected='{}'::jsonb and quoted.id is not null then raise exception 'invalid_quote' using errcode='22023'; end if;
  if shared and selected<>'{}'::jsonb and not coalesce((select shared_agents_enabled from atum_private.group_runtime_settings where singleton),false) then
    raise exception 'shared_execution_disabled' using errcode='55000'; end if;
  if selected<>'{}'::jsonb and not atum_private.addressed_room_allowed(actor_user_id,target_conversation_id) then
    raise exception 'group_addressing_unavailable' using errcode='55000';
  end if;
  -- Retirement owns the assistant row before its room revocation trigger.
  -- Never wait on that row while holding the room in the opposite order.
  perform a.id from atum.assistants a where a.id in
    (select (value->>'id')::uuid from jsonb_each(selected) where value->>'type'='assistant')
    order by a.id for share nowait;
  for item in select value from jsonb_array_elements(items) loop
    target_id:=item->'target'->>'id'; target_type:=item->'target'->>'type'; revision:=(item->>'revision')::integer;
    start_pos:=(item->>'start_offset')::integer; end_pos:=(item->>'end_offset')::integer;
    if start_pos<previous_end or end_pos<=start_pos or end_pos>char_length(btrim(target_content))
      or (start_pos>0 and substring(btrim(target_content) from start_pos for 1) !~ '[[:space:],.;:!?()]')
      or (end_pos<char_length(btrim(target_content)) and substring(btrim(target_content) from end_pos+1 for 1) !~ '[[:space:],.;:!?()]') then
      raise exception 'invalid_mention' using errcode='22023';
    end if;
    token:=substring(btrim(target_content) from start_pos+1 for end_pos-start_pos);
    if target_type='assistant' then
      select * into assistant from atum.assistants where id=target_id::uuid and owner_user_id=actor_user_id and status='active';
      if not found then raise exception 'assistant_not_addressable' using errcode='42501'; end if;
      if assistant.lifecycle_revision<>revision then raise exception 'stale_assistant' using errcode='22023'; end if;
      if lower(token)<>lower('@'||assistant.display_name)
        and not (assistant.is_default and lower(token) in ('@atum','@trợ lý')) then
        raise exception 'invalid_mention' using errcode='22023';
      end if;
    else
      select p.membership_epoch into member_epoch from atum.conversation_participants p
        where p.conversation_id=target_conversation_id and p.participant_type='specialist' and p.specialist=target_id and p.left_at is null;
      if not found then raise exception 'specialist_not_addressable' using errcode='42501'; end if;
      select * into app from atum.apps where slug=target_id;
      if not found then raise exception 'specialist_not_addressable' using errcode='42501'; end if;
      if member_epoch<>revision then raise exception 'stale_specialist' using errcode='22023'; end if;
      if lower(token)<>lower('@'||app.display_name) then raise exception 'invalid_mention' using errcode='22023'; end if;
    end if;
    previous_end:=end_pos;
  end loop;
  select membership_epoch into actor_epoch from atum.conversation_participants
    where conversation_id=target_conversation_id and participant_type='user' and user_id=actor_user_id and left_at is null;
  -- Validate an implicit reply target before inserting the source, even if no
  -- explicit mention exists. Duplicate reply+mention uses the mention consent.
  for entry in select value from jsonb_each(selected) loop
    if shared and entry->>'type'='assistant' then
      if not shared_negotiated then raise exception 'shared_client_required' using errcode='55000'; end if;
      if not exists(select 1 from atum.conversation_participants p join atum.assistants a on a.id=p.assistant_id
        where p.conversation_id=target_conversation_id and p.participant_type='assistant' and p.left_at is null
          and a.id=(entry->>'id')::uuid and a.owner_user_id=actor_user_id and a.status='active') then
        raise exception 'assistant_not_addressable' using errcode='42501'; end if;
    end if;
    if entry->>'type'='specialist' and not exists(select 1 from atum.conversation_participants p
      join atum.apps a on a.slug=p.specialist
      where p.conversation_id=target_conversation_id and p.participant_type='specialist'
        and p.specialist=entry->>'id' and p.left_at is null) then
      raise exception 'specialist_not_addressable' using errcode='42501';
    end if;
    select allowed into rate_allowed from atum.check_rate_limit('mention:'||actor_user_id::text,30,3600);
    if not coalesce(rate_allowed,false) then raise exception 'rate_limited' using errcode='P0001'; end if;
  end loop;
  insert into atum.messages(id,conversation_id,sender_type,sender_id,content,metadata,reply_to_message_id,client_message_id,request_fingerprint)
    values(target_message_id,target_conversation_id,'user',actor_user_id::text,btrim(target_content),
      jsonb_build_object('client_message_id',target_message_id,'locale',target_locale)
        ||case when quoted.id is null then '{}'::jsonb else jsonb_build_object('quoted_message',target_quoted_message) end,
      target_reply_to_message_id,target_message_id,fingerprint) returning * into source;
  for item in select value from jsonb_array_elements(items) loop
    target_type:=item->'target'->>'type'; target_id:=item->'target'->>'id';
    start_pos:=(item->>'start_offset')::integer; end_pos:=(item->>'end_offset')::integer;
    insert into atum.message_mentions(message_id,conversation_id,mentioned_agent,owner_user_id,revision,
      start_offset,end_offset,source_version,mention_token,target_type,assistant_id,specialist_id)
      values(source.id,target_conversation_id,null,actor_user_id,(item->>'revision')::integer,start_pos,end_pos,
        source.version,substring(source.content from start_pos+1 for end_pos-start_pos),target_type,
        case when target_type='assistant' then target_id::uuid end,case when target_type='specialist' then target_id end);
  end loop;
  for entry in select value from jsonb_each(selected) order by key loop
    target_type:=entry->>'type'; target_id:=entry->>'id';
    if target_type='assistant' then
      select * into assistant from atum.assistants where id=target_id::uuid;
      insert into atum.addressed_turn_jobs(source_message_id,conversation_id,user_id,target_type,assistant_id,
        target_revision,source_version,display_name,avatar,actor_membership_epoch,quoted_message_id,quoted_source_version,
        invocation_kind,reply_target_message_id,reply_target_version)
      values(source.id,target_conversation_id,actor_user_id,'assistant',assistant.id,
        assistant.lifecycle_revision,source.version,assistant.display_name,assistant.avatar,actor_epoch,quoted.id,quoted.version,
        entry->>'kind',case when entry->>'kind'='reply' then replied.id end,case when entry->>'kind'='reply' then replied.version end);
    else
      select * into app from atum.apps where slug=target_id;
      select membership_epoch into member_epoch from atum.conversation_participants where conversation_id=target_conversation_id
        and participant_type='specialist' and specialist=target_id and left_at is null;
      availability:=atum.group_specialist_availability(actor_user_id,target_id);
      link_state:=case when availability='available' then atum_private.app_link_state(actor_user_id,app.id) else '{}'::jsonb end;
      insert into atum.addressed_turn_jobs(source_message_id,conversation_id,user_id,target_type,specialist_id,
        target_revision,source_version,display_name,avatar,actor_membership_epoch,specialist_membership_epoch,
        invocation_kind,reply_target_message_id,reply_target_version,quoted_message_id,quoted_source_version,
        app_id,invocation_app_version_id,invocation_installation_id,invocation_link_epoch,status,last_error_code)
      values(source.id,target_conversation_id,actor_user_id,'specialist',app.slug,
        member_epoch,source.version,app.display_name,app.room_avatar,actor_epoch,member_epoch,
        entry->>'kind',case when entry->>'kind'='reply' then replied.id end,case when entry->>'kind'='reply' then replied.version end,
        quoted.id,quoted.version,app.id,app.active_version_id,(link_state->>'installation_id')::uuid,(link_state->>'link_epoch')::integer,
        case when availability='available' then 'pending' else 'dead_lettered' end,
        case when availability='available' then null else availability end);
    end if;
  end loop;
  return jsonb_build_object('message',atum.desktop_message_json(source.id),'replayed',false);
exception when lock_not_available then
  raise exception 'temporarily_unavailable' using errcode='40001',detail='group_authority_changing';
end; $$;

create or replace function atum.desktop_enqueue_room_addressed_message(
 actor_user_id uuid,target_conversation_id uuid,target_message_id uuid,target_content text,
 target_locale text,target_mentions jsonb,target_reply_to_message_id uuid,target_quoted_message jsonb
) returns jsonb language sql security definer set search_path='' as $$
 select atum_private.enqueue_room_addressed_message(actor_user_id,target_conversation_id,target_message_id,target_content,
 target_locale,target_mentions,target_reply_to_message_id,target_quoted_message,false);
$$;
create function atum.desktop_enqueue_shared_group_message(
 actor_user_id uuid,target_conversation_id uuid,target_message_id uuid,target_content text,
 target_locale text,target_mentions jsonb,target_reply_to_message_id uuid,target_quoted_message jsonb
) returns jsonb language sql security definer set search_path='' as $$
 select atum_private.enqueue_room_addressed_message(actor_user_id,target_conversation_id,target_message_id,target_content,
 target_locale,target_mentions,target_reply_to_message_id,target_quoted_message,true);
$$;

create or replace function atum_private.room_mention_targets(actor_user_id uuid,target_conversation_id uuid,shared_negotiated boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if not atum_private.addressed_room_allowed(actor_user_id,target_conversation_id) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  return jsonb_build_object('contract','atum.addressed-mentions/1','mention_cardinality',8,'targets',
    coalesce((select jsonb_agg(entry order by rank,name,id) from (
      select 0 rank,a.display_name name,a.id::text id,jsonb_build_object(
        'target',jsonb_build_object('type','assistant','id',a.id),'revision',a.lifecycle_revision,
        'display_name',a.display_name,'avatar',a.avatar,'availability',case when atum.is_group_conversation(target_conversation_id) and exists(select 1 from atum.conversations where id=target_conversation_id and context_mode='shared_group') then atum.shared_group_agent_availability(actor_user_id,a.id) else 'available' end) entry
      from atum.assistants a where a.owner_user_id=actor_user_id and a.status='active'
        and (not exists(select 1 from atum.conversations where id=target_conversation_id and context_mode='shared_group')
          or (shared_negotiated and exists(select 1 from atum.conversation_participants p
            where p.conversation_id=target_conversation_id and p.participant_type='assistant' and p.assistant_id=a.id and p.left_at is null)))
      union all
      select 1,app.display_name,app.slug,jsonb_build_object(
        'target',jsonb_build_object('type','specialist','id',app.slug),'revision',p.membership_epoch,
        'display_name',app.display_name,'avatar',app.room_avatar,
        'availability',atum.group_specialist_availability(actor_user_id,app.slug))
      from atum.conversation_participants p join atum.apps app on app.slug=p.specialist
      where p.conversation_id=target_conversation_id and p.participant_type='specialist' and p.left_at is null
    ) entries),'[]'::jsonb));
end; $$;
create or replace function atum.desktop_room_mention_targets(actor_user_id uuid,target_conversation_id uuid)
returns jsonb language sql security definer set search_path='' as $$
 select atum_private.room_mention_targets(actor_user_id,target_conversation_id,false);
$$;
create function atum.desktop_shared_group_mention_targets(actor_user_id uuid,target_conversation_id uuid)
returns jsonb language sql security definer set search_path='' as $$
 select atum_private.room_mention_targets(actor_user_id,target_conversation_id,true);
$$;


-- Stable report evidence survives participant retirement/deletion, like app slugs.
alter table atum.reports add column reported_assistant_id uuid,
 drop constraint reports_one_reported_subject_check,
 add constraint reports_one_reported_subject_check check(num_nonnulls(reported_user_id,reported_specialist,reported_assistant_id)<=1);
create or replace function atum.enforce_report_evidence_immutability()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.id is distinct from old.id
    or new.client_report_id is distinct from old.client_report_id
    or new.reason is distinct from old.reason
    or new.note is distinct from old.note
    or new.auto_blocked is distinct from old.auto_blocked
    or new.created_at is distinct from old.created_at
    or new.reported_specialist is distinct from old.reported_specialist
    or new.reported_assistant_id is distinct from old.reported_assistant_id
  then
    raise exception 'report evidence is immutable' using errcode = '22023';
  end if;
  if (new.reporter_user_id is distinct from old.reporter_user_id
      and not (old.reporter_user_id is not null and new.reporter_user_id is null))
    or (new.reported_user_id is distinct from old.reported_user_id
      and not (old.reported_user_id is not null and new.reported_user_id is null))
    or (new.conversation_id is distinct from old.conversation_id
      and not (old.conversation_id is not null and new.conversation_id is null))
    or (new.message_id is distinct from old.message_id
      and not (old.message_id is not null and new.message_id is null))
  then
    raise exception 'report evidence references are immutable' using errcode = '22023';
  end if;
  return new;
end; $$;
create or replace function atum.report_group_assistant(actor_user_id uuid, target_conversation_id uuid,
  client_operation_id uuid, target_assistant_id uuid, requested_reason atum.report_reason, requested_note text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare request_body jsonb; replay jsonb; report_id uuid;
begin
  if target_assistant_id is null or requested_reason is null
    or char_length(coalesce(requested_note, '')) > 2000 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  perform atum.group_assert_actor(actor_user_id);
  -- Authorize before inspecting specialist evidence; repeat under the room lock.
  if not atum.desktop_is_conversation_member(actor_user_id, target_conversation_id)
    or not atum.is_group_conversation(target_conversation_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform atum.lock_group_conversation(target_conversation_id);
  if not atum.desktop_is_conversation_member(actor_user_id, target_conversation_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  request_body := jsonb_build_object('conversation_id', target_conversation_id, 'assistant_id', target_assistant_id,
    'reason', requested_reason, 'note', nullif(btrim(requested_note), ''));
  replay := atum.group_operation_replay(actor_user_id, client_operation_id, 'group_assistant_report', request_body);
  if replay is not null then return replay; end if;
  if not exists(select 1 from atum.conversation_participants participant
      where participant.conversation_id = target_conversation_id and participant.participant_type = 'assistant'
        and participant.assistant_id = target_assistant_id and participant.left_at is null) then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  insert into atum.reports(client_report_id, reporter_user_id, reported_assistant_id, conversation_id, reason, note, auto_blocked)
    values(client_operation_id, actor_user_id, target_assistant_id, target_conversation_id,
      requested_reason, nullif(btrim(requested_note), ''), false)
    returning id into report_id;
  return atum.group_operation_commit(actor_user_id, client_operation_id, 'group_assistant_report', request_body,
    jsonb_build_object('conversation_id', target_conversation_id, 'report_id', report_id, 'replayed', false, 'blocked', false));
end; $$;

-- Reuse existing revocation checks, with additional immutable shared authority.
-- This wrapper retains the old implementation as a helper, not another ledger.
alter function atum_private.addressed_job_revocation_reason(atum.addressed_turn_jobs) rename to addressed_job_revocation_reason_legacy;
create or replace function atum_private.addressed_job_revocation_reason_legacy(job atum.addressed_turn_jobs)
returns text language plpgsql stable security definer set search_path='' as $$
declare source atum.messages%rowtype; reply atum.messages%rowtype; quoted atum.messages%rowtype;
  link_state jsonb; current_app atum.apps%rowtype; availability text;
begin
  if not atum.is_group_conversation(job.conversation_id) then
    if atum_private.addressed_direct_job_valid(job) then return null; end if;
    return 'mention_revoked';
  end if;
  if job.context_policy is distinct from 'addressed_only' or job.actor_membership_epoch is null
    or not atum_private.addressed_room_allowed(job.user_id,job.conversation_id)
    or not exists(select 1 from atum.conversation_participants p where p.conversation_id=job.conversation_id
      and p.participant_type='user' and p.user_id=job.user_id and p.left_at is null
      and p.membership_epoch=job.actor_membership_epoch) then return 'membership_revoked'; end if;
  select * into source from atum.messages where id=job.source_message_id;
  if source.id is null or source.sender_type<>'user' or source.sender_id<>job.user_id::text
    or source.conversation_id<>job.conversation_id or source.version<>job.source_version
    or source.recalled_at is not null then return 'mention_revoked'; end if;
  if job.target_type='assistant' then
    if not exists(select 1 from atum.assistants a where a.id=job.assistant_id
      and a.owner_user_id=job.user_id and a.status='active') then return 'assistant_retired'; end if;
  else
    if job.specialist_membership_epoch is null or not exists(select 1 from atum.conversation_participants p
      where p.conversation_id=job.conversation_id and p.participant_type='specialist'
      and p.specialist=job.specialist_id and p.left_at is null
      and p.membership_epoch=job.specialist_membership_epoch) then return 'specialist_revoked'; end if;
    availability:=atum.group_specialist_availability(job.user_id,job.specialist_id);
    if availability<>'available' then return availability; end if;
    select * into current_app from atum.apps where id=job.app_id and slug=job.specialist_id and status='active';
    if current_app.id is null or coalesce(current_app.room_context_profile,'') not in ('atum.turn-room/1','atum.turn-room/2')
      or current_app.active_version_id is distinct from job.invocation_app_version_id then return 'specialist_room_unsupported'; end if;
    link_state:=atum_private.app_link_state(job.user_id,job.app_id);
    if link_state->>'state' is distinct from 'linked'
      or (link_state->>'installation_id')::uuid is distinct from job.invocation_installation_id
      or (link_state->>'link_epoch')::integer is distinct from job.invocation_link_epoch then return 'specialist_not_linked'; end if;
  end if;
  if job.invocation_kind='reply' then
    select * into reply from atum.messages where id=job.reply_target_message_id;
    if reply.id is null or source.reply_to_message_id is distinct from reply.id
      or reply.conversation_id<>job.conversation_id or reply.recalled_at is not null
      or reply.version<>job.reply_target_version or reply.sender_type::text<>job.target_type
      or reply.sender_id<>coalesce(job.assistant_id::text,job.specialist_id) then return 'invocation_revoked'; end if;
  elsif not exists(select 1 from atum.message_mentions mm
    where mm.message_id=source.id and mm.conversation_id=job.conversation_id and mm.owner_user_id=job.user_id
      and mm.target_type=job.target_type and mm.assistant_id is not distinct from job.assistant_id
      and mm.specialist_id is not distinct from job.specialist_id and mm.source_version=job.source_version
      and mm.revision=job.target_revision
      and substring(source.content from mm.start_offset+1 for mm.end_offset-mm.start_offset)=mm.mention_token) then
    return 'mention_revoked';
  end if;
  if job.quoted_message_id is not null then
    select * into quoted from atum.messages where id=job.quoted_message_id;
    if quoted.id is null or quoted.conversation_id<>job.conversation_id or quoted.recalled_at is not null
      or quoted.version<>job.quoted_source_version or char_length(quoted.content) not between 1 and 4000 then
      return 'quote_revoked';
    end if;
  end if;
  return null;
end; $$;
create function atum_private.addressed_job_revocation_reason(job atum.addressed_turn_jobs)
returns text language plpgsql stable security definer set search_path='' as $$
declare checked atum.addressed_turn_jobs%rowtype:=job; a atum.assistants%rowtype; reason text;
begin
 if job.context_policy='shared_group' then
  if not coalesce((select shared_agents_enabled from atum_private.group_runtime_settings where singleton),false) then return 'shared_execution_disabled'; end if;
  if job.execution_venue='shared_app' and not exists(select 1 from atum.apps where id=job.app_id and room_context_profile='atum.turn-room/2') then return 'specialist_room_unsupported'; end if;
  if job.shared_credential_id is not null and not exists(select 1 from atum.device_credentials where id=job.shared_credential_id and state='active' and expires_at>clock_timestamp()) then return 'credential_revoked'; end if;
  checked.context_policy:='addressed_only';
  if not exists(select 1 from atum.conversations where id=job.conversation_id and context_mode='shared_group'
   and group_revision=(job.execution_binding->>'group_revision')::bigint) then return 'audience_changed'; end if;
  if job.target_type='assistant' then
   select * into a from atum.assistants where id=job.assistant_id;
   if a.owner_user_id is distinct from job.user_id or a.identity_id::text is distinct from job.execution_binding->>'profile_identity'
    or a.shared_device_id::text is distinct from job.execution_binding->>'device'
    or a.shared_model_alias is distinct from job.execution_binding->>'model_alias'
    or a.shared_persona_digest is distinct from job.execution_binding->>'persona_digest'
    or a.shared_persona_revision::text is distinct from job.execution_binding->>'persona_revision'
    or a.lifecycle_revision::text is distinct from job.execution_binding->>'revision'
    or a.status is distinct from 'active' then return 'agent_binding_changed'; end if;
   if not exists(select 1 from atum.conversation_participants where conversation_id=job.conversation_id
    and participant_type='assistant' and assistant_id=a.id and left_at is null
    and membership_epoch=(job.execution_binding->>'membership_epoch')::bigint) then return 'agent_removed'; end if;
   if not exists(select 1 from atum.device_installations where id=a.shared_device_id and user_id=job.user_id and state in ('paired','online')) then return 'device_revoked'; end if;
  end if;
 end if;
 reason:=atum_private.addressed_job_revocation_reason_legacy(checked);
 return reason;
end $$;


create function atum_private.claim_addressed_jobs(actor uuid,room_specialists boolean,batch_size integer,lease_seconds integer,venue text,device uuid)
returns setof atum.addressed_turn_jobs language plpgsql security definer set search_path='' as $$
declare candidate record; job atum.addressed_turn_jobs%rowtype; claimed integer:=0; reason text;
begin
  for candidate in select j.id,j.source_message_id,j.conversation_id from atum.addressed_turn_jobs j
    where (j.execution_venue=venue or (venue='room' and j.execution_venue in ('hosted','shared_app'))) and (device is null or j.execution_binding->>'device'=device::text) and (case when room_specialists then j.target_type='specialist' and j.actor_membership_epoch is not null
      else j.user_id=actor and j.target_type='assistant' end)
      and (j.status='pending' or (j.status='processing' and j.lease_expires_at<=clock_timestamp()))
    and (j.context_policy<>'shared_group' or j.attempts=0 or j.next_attempt_at<=clock_timestamp())
    order by case when j.context_policy='shared_group' and j.attempts=0 then least(j.next_attempt_at,clock_timestamp()) else j.next_attempt_at end,j.created_at,j.id limit 64
  loop
    if atum.is_group_conversation(candidate.conversation_id) then
      if not atum_private.try_lock_group_conversation(candidate.conversation_id) then continue; end if;
    elsif not pg_try_advisory_xact_lock(hashtextextended('addressed-conversation:'||candidate.conversation_id::text,0)) then
      continue;
    end if;
    perform m.id from atum.messages m where m.id=candidate.source_message_id for update skip locked;
    if not found then continue; end if;
    select * into job from atum.addressed_turn_jobs where id=candidate.id for update;
    if not found or job.status not in ('pending','processing')
      or (job.status='processing' and job.lease_expires_at>clock_timestamp()) then continue; end if;
    reason:=atum_private.addressed_job_revocation_reason(job);
    if reason is not null or job.attempts>=job.max_attempts then
      update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,
        last_error_code=coalesce(reason,'lease_expired'),updated_at=now() where id=job.id;
      continue;
    end if;
    if job.context_policy='shared_group' then
     if job.attempts>0 and job.next_attempt_at>clock_timestamp() then continue; end if;
    elsif job.next_attempt_at>now() then continue; end if;
    update atum.addressed_turn_jobs set status='processing',attempts=attempts+1,lease_token=gen_random_uuid(),
      lease_expires_at=clock_timestamp()+make_interval(secs=>greatest(30,least(coalesce(lease_seconds,150),300))),
      last_error_code=null,updated_at=now() where id=job.id returning * into job;
    return next job; claimed:=claimed+1;
    exit when claimed>=greatest(1,least(coalesce(batch_size,1),case when room_specialists then 3 else 2 end));
  end loop;
end; $$;
create or replace function atum_private.claim_addressed_jobs(actor uuid,room_specialists boolean,batch_size integer,lease_seconds integer)
returns setof atum.addressed_turn_jobs language sql security definer set search_path='' as $$
 select * from atum_private.claim_addressed_jobs(actor,room_specialists,batch_size,lease_seconds,case when room_specialists then 'room' else 'hosted' end,null);
$$;

create or replace function atum.preflight_addressed_turn_job(target_job_id uuid,target_lease_token uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; source atum.messages%rowtype; quoted_content text; reason text; subject jsonb; context jsonb; digest text;
begin
  job:=atum_private.lock_addressed_job(target_job_id);
  if job.execution_venue not in ('hosted','shared_app') or job.id is null or job.status<>'processing' or job.lease_token is distinct from target_lease_token
    or job.lease_expires_at<=clock_timestamp() then return null; end if;
  reason:=atum_private.addressed_job_revocation_reason(job);
  if reason is not null then
    update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,
      last_error_code=reason,updated_at=now() where id=job.id;
    return null;
  end if;
  select * into source from atum.messages where id=job.source_message_id;
  if job.actor_membership_epoch is null then return jsonb_build_object('content',source.content); end if;
  if job.quoted_message_id is not null then select content into quoted_content from atum.messages where id=job.quoted_message_id; end if;
  if job.target_type='specialist' then
    subject:=atum_private.app_link_state(job.user_id,job.app_id);
    subject:=jsonb_build_object('subject_id',subject->>'pairwise_subject','installation_id',subject->>'installation_id','link_epoch',job.invocation_link_epoch,
      'locale',coalesce(source.metadata->>'locale','vi'),
      'display_name',coalesce((select h.display_name from atum.handles h where h.user_id=job.user_id),'Member'));
  end if;
  if job.execution_venue='shared_app' then
    context:=atum_private.shared_group_context(job);
    if context ? 'context_error' or (context->>'source_clipped')::boolean then
      perform atum.fail_addressed_turn_job(job.id,job.lease_token,'shared_history_unavailable',false); return null;
    end if;
    digest:=encode(extensions.digest(context::text,'sha256'),'hex');
    if job.shared_context_digest is not null and job.shared_context_digest<>digest then
      perform atum.fail_addressed_turn_job(job.id,job.lease_token,'context_changed',false); return null;
    end if;
    update atum.addressed_turn_jobs set shared_context_digest=digest where id=job.id;
  end if;
  return jsonb_build_object('content',source.content,'quoted_content',quoted_content,'invocation_kind',job.invocation_kind,
    'target_type',job.target_type,'specialist_id',job.specialist_id,'app_id',job.app_id,
    'context_policy',job.context_policy,'subject',subject)
    || case when context is null then '{}'::jsonb else jsonb_build_object('history',context-'context_mode'-'conversation_id'-'source_clipped') end;
end; $$;
create function atum_private.shared_group_context(job atum.addressed_turn_jobs) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare messages jsonb; n integer; result jsonb; text_value text; source_order bigint;
begin
 select shared_order into source_order from atum.messages
  where id=job.source_message_id and conversation_id=job.conversation_id;
 if source_order is null or exists(select 1 from atum.messages where conversation_id=job.conversation_id and shared_order is null) then return jsonb_build_object('context_error','shared_history_unavailable'); end if;
 select count(*) into n from (select 1 from atum.messages m
  where m.conversation_id=job.conversation_id and m.shared_order<=source_order and m.recalled_at is null limit 13) visible;
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'version',version,'speaker',jsonb_build_object('kind',sender_type,'id',speaker_id,'display_name',left(coalesce(nullif(speaker_name,''),'Member'),120)),'text',content) order by shared_order),'[]')
 into messages from (select m.*,
   case when job.execution_venue='shared_app' then 'sp_'||encode(extensions.digest(
    job.app_id::text||':'||m.sender_type::text||':'||m.sender_id,'sha256'),'hex') else m.sender_id end as speaker_id,
   case m.sender_type::text
   when 'user' then (select display_name from atum.handles where user_id::text=m.sender_id)
   when 'assistant' then (select display_name from atum.assistants where id::text=m.sender_id)
   when 'specialist' then (select display_name from atum.apps where slug=m.sender_id)
   end as speaker_name
  from atum.messages m
  where m.conversation_id=job.conversation_id and m.shared_order<=source_order and m.recalled_at is null
  order by m.shared_order desc limit 12) bounded;
 result:=jsonb_build_object('conversation_id',job.conversation_id,'messages',messages,'watermark',job.source_message_id,'truncated',n>12,'source_clipped',false,'context_mode','shared_group');
 -- Keep the newest usable context; fence checks must never roll settlement
 -- back merely because the latest legal message exceeds the context budget.
 while char_length(result::text)>6000 loop
  result:=jsonb_set(result,'{truncated}','true');
  if jsonb_array_length(result->'messages')>1 then
   result:=jsonb_set(result,'{messages}',(result->'messages')-0);
  else
   result:=jsonb_set(result,'{source_clipped}','true');
   text_value:=result#>>'{messages,0,text}';
   result:=jsonb_set(result,'{messages,0,text}',to_jsonb(left(text_value,
    greatest(0,char_length(text_value)-(char_length(result::text)-6000)-16))));
  end if;
 end loop;
 return result;
end $$;
create function atum_private.shared_group_preflight(actor uuid,credential bytea,job_id uuid,lease uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; device uuid; reason text; context jsonb; digest text;
begin
 device:=atum_private.shared_device(actor,credential);
 job:=atum_private.lock_addressed_job(job_id);
 if job.id is null then return jsonb_build_object('state','gone'); end if;
 if job.user_id is distinct from actor or job.execution_venue is distinct from 'owner_device'
  or job.execution_binding->>'device' is distinct from device::text then raise exception 'execution_denied' using errcode='42501'; end if;
 if job.status='completed' then return jsonb_build_object('state','completed','reply_id',job.terminal_reply_id,'conversation_id',job.conversation_id); end if;
 if job.status='dead_lettered' then return jsonb_build_object('state','denied','error',coalesce(job.last_error_code,'shared_execution_denied'),'conversation_id',job.conversation_id); end if;
 if job.status<>'processing' or job.lease_token is distinct from lease or job.lease_expires_at<=clock_timestamp() then return null; end if;
 reason:=atum_private.addressed_job_revocation_reason(job);
 if reason is not null then return jsonb_build_object('state','denied','error',reason,'conversation_id',job.conversation_id); end if;
 context:=atum_private.shared_group_context(job);
 if context ? 'context_error' then return jsonb_build_object('state','denied','error',context->>'context_error','conversation_id',job.conversation_id); end if;
 if (context->>'source_clipped')::boolean then return jsonb_build_object('state','denied','error','source_too_large','context',context,'conversation_id',job.conversation_id); end if;
 digest:=encode(extensions.digest(context::text,'sha256'),'hex');
 if job.shared_context_digest is not null and job.shared_context_digest<>digest then return jsonb_build_object('state','denied','error','context_changed','conversation_id',job.conversation_id); end if;
 update atum.addressed_turn_jobs set shared_context_digest=digest where id=job.id;
 return jsonb_build_object('state','ready','job_id',job.id,'binding',job.execution_binding,'context',context,'context_digest',digest);
end $$;


create or replace function atum.persist_addressed_turn_reply(target_job_id uuid,target_lease_token uuid,target_reply_id uuid,reply_text text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; reply_id uuid; reason text; identity jsonb;
begin
  job:=atum_private.lock_addressed_job(target_job_id);
  if job.id is null then return null; end if;
  if job.context_policy='shared_group' and (job.shared_context_digest is null or
    encode(extensions.digest(atum_private.shared_group_context(job)::text,'sha256'),'hex') is distinct from job.shared_context_digest) then return null; end if;
  if job.execution_venue='owner_device' and not exists(select 1 from atum.owner_managed_reservations r
    where r.id=job.shared_reservation_id and r.shared_job_id=job.id and r.status='settled'
    and exists(select 1 from atum.owner_managed_provider_attempts a where a.reservation_id=r.id and a.status='completed')) then return null; end if;
  if job.status='completed' then return jsonb_build_object('state','completed','reply_id',job.terminal_reply_id,'deduplicated',true); end if;
  if job.status<>'processing' or job.lease_token is distinct from target_lease_token or job.lease_expires_at<=clock_timestamp() then return null; end if;
  reason:=atum_private.addressed_job_revocation_reason(job);
  if reason is not null then
    update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,
      last_error_code=reason,updated_at=now() where id=job.id;
    return jsonb_build_object('state','dead_lettered','error_code',reason);
  end if;
  if target_reply_id is null or reply_text is null or char_length(btrim(reply_text)) not between 1 and 50000 then
    raise exception 'invalid_reply' using errcode='22023';
  end if;
  identity:=case when job.target_type='assistant' then
    jsonb_build_object('assistant_of',job.user_id,'assistant_identity',jsonb_build_object('id',job.assistant_id,
      'owner_user_id',job.user_id,'display_name',job.display_name,'avatar',job.avatar,'avatar_url',job.avatar_url,'revision',job.target_revision))
    else jsonb_build_object('specialist_identity',jsonb_build_object('specialist',job.specialist_id,
      'display_name',job.display_name,'avatar',job.avatar,'avatar_url',job.avatar_url,'revision',job.target_revision)) end;
  identity:=identity||jsonb_build_object('participant',jsonb_strip_nulls(jsonb_build_object(
    'kind',case when job.target_type='assistant' then 'assistant' else 'app' end,
    'id',coalesce(job.assistant_id,job.app_id),'owner_user_id',job.user_id,
    'display_name',job.display_name,'avatar_url',job.avatar_url,
    'owner_display_name',(select h.display_name from atum.handles h where h.user_id=job.user_id))));
  insert into atum.messages(id,conversation_id,sender_type,sender_id,content,reply_to_message_id,metadata)
    values(target_reply_id,job.conversation_id,job.target_type::atum.message_sender_type,coalesce(job.assistant_id::text,job.specialist_id),btrim(reply_text),job.source_message_id,
      jsonb_build_object('addressed_job_id',job.id,'mention_job_id',job.id,'mention_message_id',job.source_message_id,
        'turn_id',job.source_message_id,'dispatch_job_id',job.id)||identity) returning id into reply_id;
  update atum.addressed_turn_jobs set status='completed',terminal_reply_id=reply_id,lease_token=null,lease_expires_at=null,
    completed_at=now(),updated_at=now(),last_error_code=null where id=job.id;
  return jsonb_build_object('state','completed','reply_id',reply_id,'deduplicated',false);
end; $$;
create function atum.create_shared_group(actor uuid,title text,humans uuid[],apps text[],agents uuid[],operation_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare request_body jsonb; replay jsonb; room jsonb; target uuid; slug text;
begin
 perform atum.group_assert_actor(actor);
 if not coalesce((select shared_agents_enabled and addressing_enabled from atum_private.group_runtime_settings where singleton),false) then
  raise exception 'feature_unavailable' using errcode='55000'; end if;
 if agents is null or apps is null or cardinality(agents)>4 or cardinality(apps)>4
  or array_position(agents,null) is not null or array_position(apps,null) is not null
  or (select count(distinct x) from unnest(agents) x)<>cardinality(agents)
  or (select count(distinct x) from unnest(apps) x)<>cardinality(apps) then
  raise exception 'invalid_request' using errcode='22023'; end if;
 request_body:=jsonb_build_object('title',title,'humans',humans,'apps',apps,'agents',agents,'context_mode','shared_group');
 replay:=atum.group_operation_replay(actor,operation_id,'create_shared_group',request_body);
 if replay is not null then return replay; end if;
 room:=atum_private.create_group_conversation(actor,title,humans,gen_random_uuid(),'shared_group');
 foreach slug in array apps loop perform atum.add_group_specialist(actor,(room->>'conversation_id')::uuid,slug,gen_random_uuid()); end loop;
 foreach target in array agents loop perform atum.mutate_shared_group_agent(actor,(room->>'conversation_id')::uuid,target,gen_random_uuid(),true); end loop;
 return atum.group_operation_commit(actor,operation_id,'create_shared_group',request_body,room);
end $$;

create function atum.desktop_group_detail_v4(actor_user_id uuid,target_conversation_id uuid,
 before_created_at timestamptz default null,before_event_id uuid default null,requested_limit integer default 100)
returns jsonb language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
 result:=atum.desktop_group_detail_v3(actor_user_id,target_conversation_id,before_created_at,before_event_id,requested_limit);
 if exists(select 1 from atum.conversations where id=target_conversation_id and context_mode='shared_group') then
  result:=jsonb_set(result,'{group}',(result->'group')||jsonb_build_object('context_mode','shared_group','assistants',
   coalesce((select jsonb_agg(atum.shared_group_agent_json(actor_user_id,p.assistant_id,p.membership_epoch) order by p.created_at,p.id)
    from atum.conversation_participants p where p.conversation_id=target_conversation_id and p.participant_type='assistant' and p.left_at is null),'[]')));
 end if;
 return result;
end $$;

create function atum.claim_shared_group_job(actor uuid,credential bytea) returns jsonb
language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; request jsonb;
begin
 perform atum.group_assert_actor(actor);
 if not coalesce((select shared_agents_enabled from atum_private.group_runtime_settings where singleton),false) then
  raise exception 'feature_unavailable' using errcode='55000'; end if;
 select * into job from atum_private.claim_addressed_jobs(actor,false,1,300,'owner_device',atum_private.shared_device(actor,credential)) limit 1;
 if job.id is null then return jsonb_build_object('job',null); end if;
 request:=atum_private.shared_group_preflight(actor,credential,job.id,job.lease_token);
 return jsonb_build_object('job',jsonb_build_object('job_id',job.id,'conversation_id',job.conversation_id,'lease_token',job.lease_token,
  'reservation_id',job.shared_reservation_id,'request',request));
end $$;

create function atum.preflight_shared_group_job(actor uuid,credential bytea,job_id uuid,lease uuid,heartbeat boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
 result:=atum_private.shared_group_preflight(actor,credential,job_id,lease);
 if result->>'state'='ready' and heartbeat then
  update atum.addressed_turn_jobs set lease_expires_at=clock_timestamp()+interval '300 seconds' where id=job_id;
 end if;
 return result;
end $$;

create function atum.reserve_shared_group_model(actor uuid,credential bytea,job_id uuid,lease uuid,model_alias text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare result jsonb; job atum.addressed_turn_jobs%rowtype; prior_sub text;
begin
 result:=atum_private.shared_group_preflight(actor,credential,job_id,lease);
 if result is null or result->>'state'<>'ready' then raise exception 'shared_execution_denied' using errcode='42501'; end if;
 job:=atum_private.lock_addressed_job(job_id);
 if job.execution_binding->>'model_alias' is distinct from model_alias then raise exception 'shared_execution_denied' using errcode='42501'; end if;
 if job.shared_reservation_id is not null then return jsonb_build_object('state','reconciliation_pending'); end if;
 prior_sub:=current_setting('request.jwt.claim.sub',true);
 perform set_config('request.jwt.claim.sub',actor::text,true);
 result:=atum.reserve_owner_managed_alias(model_alias);
 perform set_config('request.jwt.claim.sub',coalesce(prior_sub,''),true);
 if result->>'reservation_id' is not null then
  update atum.owner_managed_reservations set shared_job_id=job.id where id=(result->>'reservation_id')::uuid;
  update atum.addressed_turn_jobs set shared_reservation_id=(result->>'reservation_id')::uuid,
   shared_credential_id=(select id from atum.device_credentials where credential_digest=credential and state='active') where id=job.id;
 end if;
 return result;
end $$;

-- Billing has already settled through the deployed managed completion route.
-- Devices provide only their exact text, never usage or prices.
create function atum.complete_shared_group_job(actor uuid,credential bytea,job_id uuid,lease uuid,reply_id uuid,reply text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
 result:=atum_private.shared_group_preflight(actor,credential,job_id,lease);
 if result->>'state'='completed' then return result; end if;
 if result is null or result->>'state'<>'ready' then return result; end if;
 return atum.persist_addressed_turn_reply(job_id,lease,reply_id,reply);
end $$;

create function atum.fail_shared_group_job(actor uuid,credential bytea,job_id uuid,lease uuid,error_code text)
returns void language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; device uuid;
begin
 device:=atum_private.shared_device(actor,credential,false);
 job:=atum_private.lock_addressed_job(job_id);
 if job.user_id is distinct from actor or job.execution_venue is distinct from 'owner_device'
  or job.execution_binding->>'device' is distinct from device::text then raise exception 'shared_execution_denied' using errcode='42501'; end if;
 if error_code not in ('persona_not_approved','runtime_unavailable','runtime_failed','provider_reply_unavailable','account_changed','shared_execution_denied') then
  raise exception 'invalid_request' using errcode='22023'; end if;
 if job.status in ('completed','dead_lettered') then return; end if;
 if atum.fail_addressed_turn_job(job_id,lease,error_code,false) is null then
  raise exception 'shared_lease_unavailable' using errcode='42501'; end if;
end $$;

create function atum.recover_shared_group_reservation(actor uuid,reservation_id uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare reservation atum.owner_managed_reservations%rowtype; job atum.addressed_turn_jobs%rowtype; outcome jsonb;
begin
 select * into reservation from atum.owner_managed_reservations where id=reservation_id;
 if reservation.subject_id is distinct from actor or reservation.shared_job_id is null then raise exception 'shared_execution_denied' using errcode='42501'; end if;
 job:=atum_private.lock_addressed_job(reservation.shared_job_id);
 if job.status='processing' and job.lease_expires_at>clock_timestamp() then return jsonb_build_object('state','in_progress'); end if;
 outcome:=atum.finalize_owner_managed_unbilled_reservation(reservation_id,actor,'shared_runtime_recovery');
 if outcome->>'state'='settlement_required' then outcome:=atum.settle_owner_managed_provider_run(reservation_id);
 elsif outcome->>'state'='in_flight' then
  if job.id is null and reservation.expires_at>clock_timestamp() then return jsonb_build_object('state','in_progress'); end if;
  perform atum.mark_owner_managed_reconciliation(reservation_id,'shared_runtime_lost_after_dispatch');
  outcome:=jsonb_build_object('state','reconciliation_pending');
 end if;
 return outcome;
end $$;

-- Called by the existing claim cadence before new work. Enumeration is actor
-- scoped and survives a cascade-deleted job; recovery never creates attempts.
create function atum.recover_shared_group_reservations(actor uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare reservation record; outcomes jsonb:='[]';
begin
 perform atum.group_assert_actor(actor);
 for reservation in select r.id from atum.owner_managed_reservations r
  left join atum.addressed_turn_jobs j on j.id=r.shared_job_id
  where r.subject_id=actor and r.shared_job_id is not null and r.status in ('reserved','dispatched')
   and (j.id is null or j.status<>'processing' or j.lease_expires_at<=clock_timestamp())
  order by r.created_at limit 20 loop
  outcomes:=outcomes||jsonb_build_array(jsonb_build_object('reservation_id',reservation.id,'outcome',atum.recover_shared_group_reservation(actor,reservation.id)));
 end loop;
 return jsonb_build_object('outcomes',outcomes);
end $$;

-- New authority RPCs are callable only by authenticated HTTP handlers holding
-- service credentials. No authenticated/anon direct SQL execution is added.
do $$ declare f record; begin
 for f in select oid::regprocedure signature from pg_proc where
  (pronamespace='atum'::regnamespace and proname=any(array[
   'report_group_assistant','desktop_shared_group_mention_targets','desktop_enqueue_shared_group_message','register_shared_group_device','bind_shared_group_agent','unbind_shared_group_agent','shared_group_agent_availability',
   'shared_group_agent_json','desktop_shared_group_capabilities','mutate_shared_group_agent','create_shared_group',
   'desktop_group_detail_v4','claim_shared_group_job','preflight_shared_group_job','reserve_shared_group_model',
   'complete_shared_group_job','fail_shared_group_job','recover_shared_group_reservation','recover_shared_group_reservations']))
  or (pronamespace='atum_private'::regnamespace and proname=any(array[
   'room_mention_targets','enqueue_room_addressed_message','shared_message_order','shared_device','create_group_conversation','stamp_shared_execution',
   'addressed_job_revocation_reason','addressed_job_revocation_reason_legacy','claim_addressed_jobs','shared_group_context','shared_group_preflight']))
 loop
  execute format('revoke all on function %s from public,anon,authenticated',f.signature);
  execute format('grant execute on function %s to service_role',f.signature);
 end loop;
end $$;
