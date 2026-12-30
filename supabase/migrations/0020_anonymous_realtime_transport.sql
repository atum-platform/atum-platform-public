-- Identity-free private-broadcast transport for anonymous conversations.
-- Browser clients cannot subscribe to raw anonymous table changes. Database
-- triggers publish only the projection fields defined here.

create function atum.anonymous_live_conversation_id(topic_name text)
returns uuid
language sql
immutable
set search_path = ''
as $$
  select case
    when topic_name ~* '^conversation:[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}:anonymous$'
      then split_part(topic_name, ':', 2)::uuid
    else null
  end;
$$;

create function atum.can_receive_anonymous_live(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from atum.conversations conversation
    join atum.conversation_participants participant
      on participant.conversation_id = conversation.id
     and participant.participant_type = 'user'
     and participant.user_id = (select auth.uid())
    where conversation.id = target_conversation_id
      and conversation.mode = 'anonymous'
      and not atum.conversation_has_block(conversation.id, participant.user_id)
  );
$$;

create function atum.conversation_safety_topic_id(topic_name text)
returns uuid
language sql
immutable
set search_path = ''
as $$
  select case
    when topic_name ~* '^conversation:[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}:safety$'
      then split_part(topic_name, ':', 2)::uuid
    else null
  end;
$$;

create function atum.can_receive_conversation_safety(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from atum.conversation_participants participant
    where participant.conversation_id = target_conversation_id
      and participant.participant_type = 'user'
      and participant.user_id = (select auth.uid())
  );
$$;

create function atum.broadcast_anonymous_message()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_mode atum.conversation_mode;
  sender_key text;
  event_name text;
begin
  select conversation.mode into target_mode
  from atum.conversations conversation
  where conversation.id = new.conversation_id;

  if target_mode <> 'anonymous' then
    return new;
  end if;

  select settings.anon_key into sender_key
  from atum.conversation_participant_settings settings
  where settings.conversation_id = new.conversation_id
    and settings.user_id::text = new.sender_id;

  if new.sender_type <> 'user' or sender_key is null
    or new.kind <> 'text' or new.payload is not null
    or new.forwarded_from_message_id is not null then
    raise exception 'invalid_anonymous_message_projection' using errcode = '22023';
  end if;

  event_name := case when tg_op = 'INSERT' then 'message_created' else 'message_updated' end;
  perform realtime.send(
    jsonb_build_object(
      'id', new.id,
      'conversation_id', new.conversation_id,
      'sender_key', sender_key,
      'content', case when new.recalled_at is null then new.content else '' end,
      'kind', 'text',
      'created_at', new.created_at,
      'recalled_at', new.recalled_at,
      'reply_to_message_id', new.reply_to_message_id
    ),
    event_name,
    'conversation:' || new.conversation_id::text || ':anonymous',
    true
  );
  return new;
end;
$$;

create function atum.broadcast_anonymous_safety_state(target_conversation_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if exists (
    select 1 from atum.conversations conversation
    where conversation.id = target_conversation_id
      and conversation.mode = 'anonymous'
  ) then
    perform realtime.send(
      jsonb_build_object('conversation_id', target_conversation_id),
      'safety_changed',
      'conversation:' || target_conversation_id::text || ':safety',
      true
    );
  end if;
end;
$$;

create trigger messages_broadcast_anonymous_insert
  after insert on atum.messages
  for each row execute function atum.broadcast_anonymous_message();

create trigger messages_broadcast_anonymous_update
  after update of content, recalled_at on atum.messages
  for each row
  when (old.content is distinct from new.content or old.recalled_at is distinct from new.recalled_at)
  execute function atum.broadcast_anonymous_message();

revoke all on function atum.anonymous_live_conversation_id(text) from public, anon;
revoke all on function atum.can_receive_anonymous_live(uuid) from public, anon;
revoke all on function atum.conversation_safety_topic_id(text) from public, anon;
revoke all on function atum.can_receive_conversation_safety(uuid) from public, anon;
revoke all on function atum.broadcast_anonymous_message() from public, anon, authenticated;
revoke all on function atum.broadcast_anonymous_safety_state(uuid) from public, anon, authenticated;
grant execute on function atum.anonymous_live_conversation_id(text) to authenticated;
grant execute on function atum.can_receive_anonymous_live(uuid) to authenticated;
grant execute on function atum.conversation_safety_topic_id(text) to authenticated;
grant execute on function atum.can_receive_conversation_safety(uuid) to authenticated;
grant execute on function atum.broadcast_anonymous_safety_state(uuid) to service_role;

drop policy if exists "conversation participants receive live events" on realtime.messages;
create policy "conversation participants receive live events"
  on realtime.messages for select
  to authenticated
  using (
    extension in ('broadcast', 'presence')
    and (
      atum.can_use_conversation_live(atum.live_conversation_id(realtime.topic()))
      or atum.can_receive_anonymous_live(atum.anonymous_live_conversation_id(realtime.topic()))
      or atum.can_receive_conversation_safety(atum.conversation_safety_topic_id(realtime.topic()))
    )
  );

-- Anonymous clients only receive database-originated events. Client-originated
-- typing/presence remains disabled until it has an equally identity-free shape.
drop policy if exists "conversation participants send live events" on realtime.messages;
create policy "conversation participants send live events"
  on realtime.messages for insert
  to authenticated
  with check (
    extension in ('broadcast', 'presence')
    and atum.can_use_conversation_live(atum.live_conversation_id(realtime.topic()))
  );
