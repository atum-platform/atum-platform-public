-- Server-mediated anonymous conversation projection and send runtime.
--
-- Migration 0018 deliberately makes anonymous rows invisible to browser roles.
-- These service-only functions are the sole database boundary used by the
-- authenticated shell routes. They return an allowlisted, identity-free shape
-- and never expose auth UUIDs, raw participant rows, message metadata, payloads,
-- or provider audit state.

create function atum.list_anonymous_conversations(actor_user_id uuid)
returns table (
  conversation_id uuid,
  policy_id text,
  updated_at timestamptz,
  own_sender_key text,
  muted boolean,
  cleared_at timestamptz,
  blocked boolean,
  can_send boolean,
  unread_count bigint,
  last_message jsonb
)
language sql
stable
security definer
set search_path = ''
as $$
  select
    conversation.id,
    conversation.policy_id,
    conversation.updated_at,
    settings.anon_key,
    settings.muted_at is not null,
    settings.cleared_at,
    atum.conversation_has_block(conversation.id, actor_user_id),
    not atum.conversation_has_block(conversation.id, actor_user_id),
    (
      select count(*)
      from atum.messages message
      where message.conversation_id = conversation.id
        and message.created_at > coalesce(participant.read_at, '-infinity'::timestamptz)
        and message.created_at > coalesce(settings.cleared_at, '-infinity'::timestamptz)
        and message.sender_id <> actor_user_id::text
    ),
    (
      select jsonb_build_object(
        'id', message.id,
        'content', case when message.recalled_at is null then message.content else '' end,
        'created_at', message.created_at,
        'recalled_at', message.recalled_at
      )
      from atum.messages message
      where message.conversation_id = conversation.id
        and message.created_at > coalesce(settings.cleared_at, '-infinity'::timestamptz)
      order by message.created_at desc, message.id desc
      limit 1
    )
  from atum.conversations conversation
  join atum.conversation_participants participant
    on participant.conversation_id = conversation.id
   and participant.participant_type = 'user'
   and participant.user_id = actor_user_id
  join atum.conversation_participant_settings settings
    on settings.conversation_id = participant.conversation_id
   and settings.user_id = participant.user_id
  where conversation.mode = 'anonymous'
  order by conversation.updated_at desc, conversation.id desc;
$$;

create function atum.get_anonymous_conversation_history(
  actor_user_id uuid,
  target_conversation_id uuid,
  before_created_at timestamptz default null,
  before_message_id uuid default null,
  page_size integer default 50
)
returns table (
  id uuid,
  conversation_id uuid,
  sender_key text,
  is_self boolean,
  content text,
  kind text,
  created_at timestamptz,
  recalled_at timestamptz,
  reply_to_message_id uuid,
  reply_sender_key text,
  reply_is_self boolean,
  reply_content text,
  reply_recalled_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  actor_cleared_at timestamptz;
begin
  if page_size not between 1 and 100 then
    raise exception 'invalid_page_size' using errcode = '22023';
  end if;
  if (before_created_at is null) <> (before_message_id is null) then
    raise exception 'invalid_cursor' using errcode = '22023';
  end if;

  select settings.cleared_at into actor_cleared_at
  from atum.conversations conversation
  join atum.conversation_participants participant
    on participant.conversation_id = conversation.id
   and participant.participant_type = 'user'
   and participant.user_id = actor_user_id
  join atum.conversation_participant_settings settings
    on settings.conversation_id = participant.conversation_id
   and settings.user_id = participant.user_id
  where conversation.id = target_conversation_id
    and conversation.mode = 'anonymous';

  if not found then
    raise exception 'not_conversation_participant' using errcode = '42501';
  end if;

  return query
  select
    message.id,
    message.conversation_id,
    sender_settings.anon_key,
    message.sender_id = actor_user_id::text,
    case when message.recalled_at is null then message.content else '' end,
    'text'::text,
    message.created_at,
    message.recalled_at,
    message.reply_to_message_id,
    case when reply.created_at > coalesce(actor_cleared_at, '-infinity'::timestamptz)
      then reply_settings.anon_key else null end,
    case when reply.created_at > coalesce(actor_cleared_at, '-infinity'::timestamptz)
      then reply.sender_id = actor_user_id::text else null end,
    case
      when reply.created_at <= coalesce(actor_cleared_at, '-infinity'::timestamptz) then null
      when reply.recalled_at is not null then ''
      else reply.content
    end,
    case when reply.created_at > coalesce(actor_cleared_at, '-infinity'::timestamptz)
      then reply.recalled_at else null end
  from atum.messages message
  join atum.conversation_participant_settings sender_settings
    on sender_settings.conversation_id = message.conversation_id
   and sender_settings.user_id::text = message.sender_id
  left join atum.messages reply
    on reply.id = message.reply_to_message_id
   and reply.conversation_id = message.conversation_id
   and reply.sender_type = 'user'
   and reply.kind = 'text'
   and reply.payload is null
   and reply.forwarded_from_message_id is null
  left join atum.conversation_participant_settings reply_settings
    on reply_settings.conversation_id = reply.conversation_id
   and reply_settings.user_id::text = reply.sender_id
  where message.conversation_id = target_conversation_id
    and message.sender_type = 'user'
    and message.kind = 'text'
    and message.payload is null
    and message.forwarded_from_message_id is null
    and message.created_at > coalesce(actor_cleared_at, '-infinity'::timestamptz)
    and (
      before_created_at is null
      or (message.created_at, message.id) < (before_created_at, before_message_id)
    )
  order by message.created_at desc, message.id desc
  limit page_size;
end;
$$;

create function atum.send_anonymous_message(
  actor_user_id uuid,
  message_id uuid,
  target_conversation_id uuid,
  message_content text,
  reply_to_message_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  clean_content text := btrim(coalesce(message_content, ''));
  actor_sender_key text;
  existing_message atum.messages%rowtype;
begin
  if actor_user_id is null or message_id is null
    or char_length(clean_content) not between 1 and 50000 then
    raise exception 'invalid_message' using errcode = '22023';
  end if;

  select settings.anon_key into actor_sender_key
  from atum.conversations conversation
  join atum.conversation_participants participant
    on participant.conversation_id = conversation.id
   and participant.participant_type = 'user'
   and participant.user_id = actor_user_id
  join atum.conversation_participant_settings settings
    on settings.conversation_id = participant.conversation_id
   and settings.user_id = participant.user_id
  where conversation.id = target_conversation_id
    and conversation.mode = 'anonymous';

  if actor_sender_key is null then
    raise exception 'not_conversation_participant' using errcode = '42501';
  end if;
  if atum.conversation_has_block(target_conversation_id, actor_user_id) then
    raise exception 'conversation_blocked' using errcode = 'P0001';
  end if;
  if send_anonymous_message.reply_to_message_id is not null and not exists (
    select 1 from atum.messages message
    where message.id = send_anonymous_message.reply_to_message_id
      and message.conversation_id = target_conversation_id
  ) then
    raise exception 'invalid_reply_target' using errcode = '22023';
  end if;

  insert into atum.messages (
    id, conversation_id, sender_type, sender_id, content, kind, payload,
    metadata, reply_to_message_id
  ) values (
    message_id, target_conversation_id, 'user', actor_user_id::text,
    clean_content, 'text', null,
    jsonb_build_object('client_message_id', message_id),
    send_anonymous_message.reply_to_message_id
  )
  on conflict (id) do nothing;

  select * into existing_message
  from atum.messages message
  where message.id = message_id;

  if existing_message.conversation_id is distinct from target_conversation_id
    or existing_message.sender_type is distinct from 'user'
    or existing_message.sender_id is distinct from actor_user_id::text
    or existing_message.content is distinct from clean_content
    or existing_message.reply_to_message_id is distinct from
      send_anonymous_message.reply_to_message_id
  then
    raise exception 'message_idempotency_conflict' using errcode = '23505';
  end if;

  return jsonb_build_object(
    'id', existing_message.id,
    'conversation_id', existing_message.conversation_id,
    'sender_key', actor_sender_key,
    'is_self', true,
    'content', existing_message.content,
    'kind', 'text',
    'created_at', existing_message.created_at,
    'recalled_at', existing_message.recalled_at,
    'reply_to_message_id', existing_message.reply_to_message_id
  );
end;
$$;

revoke all on function atum.list_anonymous_conversations(uuid) from public, anon, authenticated;
revoke all on function atum.get_anonymous_conversation_history(uuid, uuid, timestamptz, uuid, integer) from public, anon, authenticated;
revoke all on function atum.send_anonymous_message(uuid, uuid, uuid, text, uuid) from public, anon, authenticated;
grant execute on function atum.list_anonymous_conversations(uuid) to service_role;
grant execute on function atum.get_anonymous_conversation_history(uuid, uuid, timestamptz, uuid, integer) to service_role;
grant execute on function atum.send_anonymous_message(uuid, uuid, uuid, text, uuid) to service_role;
