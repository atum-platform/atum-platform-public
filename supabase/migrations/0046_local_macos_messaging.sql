-- Additive hosted messaging authority for the local macOS desktop client.
-- All functions in this migration are service-only: the desktop route verifies
-- the bearer token, derives actor_user_id, and passes only allowlisted input.

create table atum.desktop_messaging_operations (
  actor_user_id uuid not null references auth.users (id) on delete cascade,
  operation_id uuid not null,
  operation_kind text not null,
  request_fingerprint text not null check (request_fingerprint ~ '^[0-9a-f]{64}$'),
  result jsonb not null,
  created_at timestamptz not null default now(),
  primary key (actor_user_id, operation_id)
);

create table atum.message_edit_history (
  id bigint generated always as identity primary key,
  message_id uuid not null references atum.messages (id) on delete cascade,
  version integer not null check (version >= 1),
  content text not null,
  edited_by_user_id uuid not null references auth.users (id) on delete cascade,
  replaced_at timestamptz not null default now(),
  unique (message_id, version)
);

alter table atum.messages
  add column version integer not null default 1 check (version >= 1),
  add column edited_at timestamptz,
  add column client_message_id uuid,
  add column request_fingerprint text check (
    request_fingerprint is null or request_fingerprint ~ '^[0-9a-f]{64}$'
  );

create unique index messages_desktop_client_message_unique
  on atum.messages (conversation_id, sender_id, client_message_id)
  where sender_type = 'user' and client_message_id is not null;

alter table atum.conversation_participants
  add column last_read_message_id uuid references atum.messages (id) on delete set null;

create table atum.conversation_personal_state (
  conversation_id uuid not null,
  user_id uuid not null,
  pinned_at timestamptz,
  muted_at timestamptz,
  archived_at timestamptz,
  updated_at timestamptz not null default now(),
  primary key (conversation_id, user_id),
  foreign key (conversation_id, user_id)
    references atum.conversation_participants (conversation_id, user_id)
    on delete cascade
);

create type atum.messaging_attachment_status as enum (
  'authorizing', 'uploading', 'verifying', 'ready', 'failed', 'cancelled'
);

create table atum.messaging_attachments (
  id uuid primary key default gen_random_uuid(),
  uploader_user_id uuid not null references auth.users (id) on delete cascade,
  client_attachment_id uuid not null,
  message_id uuid references atum.messages (id) on delete set null,
  filename text not null check (char_length(filename) between 1 and 255),
  content_type text not null check (char_length(content_type) between 1 and 255),
  byte_size bigint not null check (byte_size between 0 and 2147483648),
  sha256 text not null check (sha256 ~ '^[0-9a-f]{64}$'),
  storage_bucket text not null default 'atum-messaging-v1',
  storage_path text not null,
  status atum.messaging_attachment_status not null default 'authorizing',
  verified_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (uploader_user_id, client_attachment_id),
  unique (storage_bucket, storage_path),
  check ((status = 'ready') = (verified_at is not null))
);

create table atum.messaging_change_ledger (
  change_id bigint generated always as identity primary key,
  user_id uuid not null references auth.users (id) on delete cascade,
  entity text not null check (entity in (
    'conversation', 'participant', 'message', 'reaction', 'read_state', 'attachment'
  )),
  operation text not null check (operation in ('upsert', 'delete')),
  entity_id text not null,
  conversation_id uuid references atum.conversations (id) on delete cascade,
  value jsonb,
  occurred_at timestamptz not null default now()
);

create index messaging_change_ledger_user_cursor_idx
  on atum.messaging_change_ledger (user_id, change_id);

create extension if not exists pg_trgm with schema extensions;
create index messages_desktop_search_idx
  on atum.messages using gin (to_tsvector('simple'::regconfig, content))
  where recalled_at is null;
create index messaging_attachments_filename_search_idx
  on atum.messaging_attachments using gin (lower(filename) extensions.gin_trgm_ops);

create table atum.desktop_messaging_cursors (
  token uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  cursor_kind text not null check (cursor_kind in ('sync', 'conversations', 'messages', 'search')),
  position jsonb not null,
  expires_at timestamptz not null default now() + interval '30 days',
  created_at timestamptz not null default now()
);

create index desktop_messaging_cursors_user_idx
  on atum.desktop_messaging_cursors (user_id, cursor_kind, expires_at);

create index conversations_desktop_roster_idx
  on atum.conversations (mode, updated_at desc, id desc);

-- Resolve the desktop's single login field without exposing auth.users or
-- requiring discovery consent. Not-found and ambiguous identifiers return
-- null; the route deliberately maps both to the password provider's generic
-- invalid-credentials response.
create function atum.desktop_resolve_login_email(login_identifier text)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  candidate text := lower(btrim(login_identifier));
  normalized_phone text;
  resolved_email text;
  matches bigint;
begin
  if candidate = '' or char_length(candidate) > 254 then return null; end if;
  normalized_phone := regexp_replace(candidate, '[[:space:]().-]', '', 'g');

  if candidate ~ '^[^[:space:]@]+@[^[:space:]@]+$' then
    select count(*), min(lower(account.email)) into matches, resolved_email
    from auth.users account where lower(account.email) = candidate;
  elsif normalized_phone ~ '^0[0-9]{9}$'
     or normalized_phone ~ '^84[0-9]{9}$'
     or normalized_phone ~ '^\+84[0-9]{9}$' then
    if normalized_phone ~ '^0[0-9]{9}$' then
      normalized_phone := '+84' || substring(normalized_phone from 2);
    elsif normalized_phone ~ '^84[0-9]{9}$' then
      normalized_phone := '+' || normalized_phone;
    end if;
    if normalized_phone !~ '^\+84[0-9]{9}$' then return null; end if;
    select count(*), min(lower(account.email)) into matches, resolved_email
    from auth.users account
    where regexp_replace(coalesce(account.phone, ''), '[[:space:]().-]', '', 'g') = normalized_phone;
  elsif candidate ~ '^@[a-z0-9][a-z0-9-]{2,31}$'
     or candidate ~ '^[a-z0-9][a-z0-9-]{2,31}$' then
    candidate := ltrim(candidate, '@');
    select count(*), min(lower(account.email)) into matches, resolved_email
    from atum.handles handle join auth.users account on account.id = handle.user_id
    where handle.handle = candidate;
  else
    return null;
  end if;

  return case when matches = 1 then resolved_email else null end;
end;
$$;

-- Seed the durable ledger for pre-existing normal conversations so a cursorless
-- first desktop sync is a bounded current snapshot, not an empty success.
insert into atum.messaging_change_ledger (
  user_id, entity, operation, entity_id, conversation_id, value, occurred_at
)
select participant.user_id, 'conversation', 'upsert', conversation.id::text,
  conversation.id, jsonb_build_object('updated_at', conversation.updated_at), conversation.updated_at
from atum.conversations conversation
join atum.conversation_participants participant on participant.conversation_id = conversation.id
where conversation.mode = 'normal' and participant.participant_type = 'user'
  and participant.user_id is not null;

insert into atum.messaging_change_ledger (
  user_id, entity, operation, entity_id, conversation_id, value, occurred_at
)
select participant.user_id, 'message', 'upsert', message.id::text,
  message.conversation_id, jsonb_build_object('version', message.version), message.created_at
from atum.messages message
join atum.conversations conversation on conversation.id = message.conversation_id
join atum.conversation_participants participant on participant.conversation_id = message.conversation_id
where conversation.mode = 'normal' and participant.participant_type = 'user'
  and participant.user_id is not null;

alter table atum.desktop_messaging_operations enable row level security;
alter table atum.message_edit_history enable row level security;
alter table atum.conversation_personal_state enable row level security;
alter table atum.messaging_attachments enable row level security;
alter table atum.messaging_change_ledger enable row level security;
alter table atum.desktop_messaging_cursors enable row level security;

revoke all on atum.desktop_messaging_operations from public, anon, authenticated;
revoke all on atum.message_edit_history from public, anon, authenticated;
revoke all on atum.conversation_personal_state from public, anon, authenticated;
revoke all on atum.messaging_attachments from public, anon, authenticated;
revoke all on atum.messaging_change_ledger from public, anon, authenticated;
revoke all on atum.desktop_messaging_cursors from public, anon, authenticated;
revoke update (version, edited_at, client_message_id, request_fingerprint) on atum.messages
  from authenticated;
revoke insert (version, edited_at, client_message_id, request_fingerprint) on atum.messages
  from authenticated;
revoke update (last_read_message_id) on atum.conversation_participants from authenticated;

grant all on atum.desktop_messaging_operations to service_role;
grant all on atum.message_edit_history to service_role;
grant all on atum.conversation_personal_state to service_role;
grant all on atum.messaging_attachments to service_role;
grant all on atum.messaging_change_ledger to service_role;
grant all on atum.desktop_messaging_cursors to service_role;
grant usage, select on all sequences in schema atum to service_role;

insert into storage.buckets (id, name, public, file_size_limit)
values ('atum-messaging-v1', 'atum-messaging-v1', false, 2147483648)
on conflict (id) do update
set public = false, file_size_limit = excluded.file_size_limit;

-- No storage.objects policy is created. Upload/download access is only through
-- short-lived signed URLs minted after the service-only metadata checks below.

create function atum.desktop_is_conversation_member(actor_user_id uuid, target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from atum.conversation_participants participant
    join atum.conversations conversation on conversation.id = participant.conversation_id
    where participant.conversation_id = target_conversation_id
      and participant.participant_type = 'user'
      and participant.user_id = actor_user_id
      and conversation.mode = 'normal'
  );
$$;

create function atum.desktop_user_sync_topic_id(topic_name text)
returns uuid
language sql
immutable
set search_path = ''
as $$
  select case
    when topic_name ~* '^user:[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}:messaging:v1$'
      then split_part(topic_name, ':', 2)::uuid
    else null
  end;
$$;

create function atum.desktop_typing_topic_id(topic_name text)
returns uuid
language sql
immutable
set search_path = ''
as $$
  select case
    when topic_name ~* '^conversation:[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}:typing:v1$'
      then split_part(topic_name, ':', 2)::uuid
    else null
  end;
$$;

create function atum.desktop_can_receive_sync(target_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select target_user_id is not null and target_user_id = (select auth.uid());
$$;

create function atum.desktop_can_use_typing(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select target_conversation_id is not null
    and atum.desktop_is_conversation_member((select auth.uid()), target_conversation_id);
$$;

revoke all on function atum.desktop_user_sync_topic_id(text) from public, anon;
revoke all on function atum.desktop_typing_topic_id(text) from public, anon;
revoke all on function atum.desktop_can_receive_sync(uuid) from public, anon;
revoke all on function atum.desktop_can_use_typing(uuid) from public, anon;
grant execute on function atum.desktop_user_sync_topic_id(text) to authenticated;
grant execute on function atum.desktop_typing_topic_id(text) to authenticated;
grant execute on function atum.desktop_can_receive_sync(uuid) to authenticated;
grant execute on function atum.desktop_can_use_typing(uuid) to authenticated;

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
      or atum.desktop_can_receive_sync(atum.desktop_user_sync_topic_id(realtime.topic()))
      or atum.desktop_can_use_typing(atum.desktop_typing_topic_id(realtime.topic()))
    )
  );

drop policy if exists "conversation participants send live events" on realtime.messages;
create policy "conversation participants send live events"
  on realtime.messages for insert
  to authenticated
  with check (
    extension in ('broadcast', 'presence')
    and (
      atum.can_use_conversation_live(atum.live_conversation_id(realtime.topic()))
      or (
        atum.desktop_can_use_typing(atum.desktop_typing_topic_id(realtime.topic()))
        and event = 'typing'
        and payload ? 'active'
        and jsonb_typeof(payload -> 'active') = 'boolean'
        and payload - 'active' = '{}'::jsonb
      )
    )
  );

create function atum.desktop_message_json(target_message_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'id', message.id,
    'conversation_id', message.conversation_id,
    'sender', jsonb_build_object('type', message.sender_type, 'id', message.sender_id),
    'content', case when message.recalled_at is null then message.content else '' end,
    'kind', message.kind,
    'attachments', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', attachment.id, 'filename', attachment.filename,
        'content_type', attachment.content_type, 'byte_size', attachment.byte_size,
        'sha256', attachment.sha256, 'status', attachment.status
      ) order by attachment.created_at, attachment.id)
      from atum.messaging_attachments attachment
      where attachment.message_id = message.id and attachment.status = 'ready'
    ), '[]'::jsonb),
    'reply_to_message_id', message.reply_to_message_id,
    'forwarded_from', case when message.forwarded_from_message_id is null then null
      else jsonb_build_object('message_id', message.forwarded_from_message_id) end,
    'reactions', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', reaction.id, 'emoji', reaction.emoji, 'user_id', reaction.user_id,
        'created_at', reaction.created_at
      ) order by reaction.created_at, reaction.id)
      from atum.message_reactions reaction where reaction.message_id = message.id
    ), '[]'::jsonb),
    'version', message.version,
    'created_at', message.created_at,
    'edited_at', message.edited_at,
    'recalled_at', message.recalled_at,
    'delivery', 'sent'
  )
  from atum.messages message where message.id = target_message_id;
$$;

create function atum.desktop_search_messages(
  actor_user_id uuid,
  search_query text,
  target_conversation_id uuid,
  target_kind text,
  after_created_at timestamptz,
  after_message_id uuid,
  requested_limit integer
)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'message', atum.desktop_message_json(result.id),
    'match', case when result.content_match then
      jsonb_build_object('field', 'content', 'query', search_query)
    else jsonb_build_object(
      'field', 'filename', 'query', search_query,
      'attachment_ids', result.filename_attachment_ids
    ) end
  ) order by result.created_at desc, result.id desc), '[]'::jsonb)
  from (
    select message.id, message.created_at,
      to_tsvector('simple'::regconfig, message.content)
        @@ plainto_tsquery('simple'::regconfig, search_query) as content_match,
      coalesce((select jsonb_agg(attachment.id order by attachment.id)
        from atum.messaging_attachments attachment
        where attachment.message_id = message.id and attachment.status = 'ready'
          and lower(attachment.filename) like '%' || lower(search_query) || '%'), '[]'::jsonb)
        as filename_attachment_ids
    from atum.messages message
    where message.recalled_at is null
      and atum.desktop_is_conversation_member(actor_user_id, message.conversation_id)
      and (target_conversation_id is null or message.conversation_id = target_conversation_id)
      and (target_kind is null or message.kind = target_kind)
      and (
        to_tsvector('simple'::regconfig, message.content)
          @@ plainto_tsquery('simple'::regconfig, search_query)
        or exists (
          select 1 from atum.messaging_attachments attachment
          where attachment.message_id = message.id and attachment.status = 'ready'
            and lower(attachment.filename) like '%' || lower(search_query) || '%'
        )
      )
      and (after_created_at is null or (message.created_at, message.id) < (after_created_at, after_message_id))
    order by message.created_at desc, message.id desc
    limit requested_limit
  ) result;
$$;

create function atum.desktop_append_messaging_change(
  target_conversation_id uuid,
  target_entity text,
  target_operation text,
  target_entity_id text,
  target_value jsonb default null
)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  newest_change bigint;
  participant record;
begin
  for participant in
    select distinct cp.user_id
    from atum.conversation_participants cp
    where cp.conversation_id = target_conversation_id
      and cp.participant_type = 'user' and cp.user_id is not null
  loop
    insert into atum.messaging_change_ledger (
      user_id, entity, operation, entity_id, conversation_id, value
    ) values (
      participant.user_id, target_entity, target_operation, target_entity_id,
      target_conversation_id, target_value
    ) returning change_id into newest_change;
    perform realtime.send(
      jsonb_build_object('cursor_hint', newest_change::text),
      'sync_available',
      'user:' || participant.user_id::text || ':messaging:v1',
      true
    );
  end loop;
  return newest_change;
end;
$$;

create function atum.desktop_messages_change_trigger()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform atum.desktop_append_messaging_change(
    coalesce(new.conversation_id, old.conversation_id), 'message',
    case when tg_op = 'DELETE' then 'delete' else 'upsert' end,
    coalesce(new.id, old.id)::text,
    case when tg_op = 'DELETE' then null
      else jsonb_build_object('version', new.version) end
  );
  return coalesce(new, old);
end;
$$;

create trigger messages_desktop_change
  after insert or update or delete on atum.messages
  for each row execute function atum.desktop_messages_change_trigger();

create function atum.desktop_reactions_change_trigger()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  conversation_id uuid;
begin
  select message.conversation_id into conversation_id
  from atum.messages message where message.id = coalesce(new.message_id, old.message_id);
  if conversation_id is not null then
    perform atum.desktop_append_messaging_change(
      conversation_id, 'reaction',
      case when tg_op = 'DELETE' then 'delete' else 'upsert' end,
      coalesce(new.id, old.id)::text,
      case when tg_op = 'DELETE' then null
        else jsonb_build_object('message_id', new.message_id, 'emoji', new.emoji) end
    );
  end if;
  return coalesce(new, old);
end;
$$;

create trigger message_reactions_desktop_change
  after insert or delete on atum.message_reactions
  for each row execute function atum.desktop_reactions_change_trigger();

create function atum.desktop_attachments_change_trigger()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  conversation_id uuid;
begin
  if coalesce(new.message_id, old.message_id) is not null then
    select message.conversation_id into conversation_id
    from atum.messages message where message.id = coalesce(new.message_id, old.message_id);
  end if;
  if conversation_id is not null then
    perform atum.desktop_append_messaging_change(
      conversation_id, 'attachment',
      case when tg_op = 'DELETE' then 'delete' else 'upsert' end,
      coalesce(new.id, old.id)::text,
      case when tg_op = 'DELETE' then null
        else jsonb_build_object('status', new.status, 'message_id', new.message_id) end
    );
  end if;
  return coalesce(new, old);
end;
$$;

create trigger messaging_attachments_desktop_change
  after insert or update of status, message_id or delete on atum.messaging_attachments
  for each row execute function atum.desktop_attachments_change_trigger();

create function atum.desktop_send_message(
  actor_user_id uuid,
  target_conversation_id uuid,
  requested_client_message_id uuid,
  message_content text,
  message_locale text,
  target_reply_to_message_id uuid,
  target_attachment_ids uuid[],
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  existing atum.messages%rowtype;
  created atum.messages%rowtype;
  attachment_count integer;
begin
  if actor_user_id is null or requested_client_message_id is null
    or char_length(btrim(coalesce(message_content, ''))) = 0
    or char_length(message_content) > 20000
    or message_locale not in ('vi', 'en')
    or normalized_request_fingerprint !~ '^[0-9a-f]{64}$'
    or coalesce(cardinality(target_attachment_ids), 0) > 10
  then raise exception 'invalid_request' using errcode = '22023'; end if;
  if not atum.desktop_is_conversation_member(actor_user_id, target_conversation_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'desktop-message:' || actor_user_id::text || ':' || target_conversation_id::text || ':' || requested_client_message_id::text, 0
  ));
  select * into existing from atum.messages message
  where message.conversation_id = target_conversation_id
    and message.sender_type = 'user' and message.sender_id = actor_user_id::text
    and message.client_message_id = requested_client_message_id;
  if found then
    if existing.request_fingerprint is distinct from normalized_request_fingerprint then
      raise exception 'idempotency_conflict' using errcode = '23505';
    end if;
    return jsonb_build_object('message', atum.desktop_message_json(existing.id), 'replayed', true);
  end if;
  if target_reply_to_message_id is not null and not exists (
    select 1 from atum.messages reply
    where reply.id = target_reply_to_message_id and reply.conversation_id = target_conversation_id
  ) then raise exception 'invalid_request' using errcode = '22023'; end if;
  select count(*) into attachment_count from atum.messaging_attachments attachment
  where attachment.id = any(coalesce(target_attachment_ids, '{}'::uuid[]))
    and attachment.uploader_user_id = actor_user_id
    and attachment.status = 'ready' and attachment.message_id is null;
  if attachment_count <> coalesce(cardinality(target_attachment_ids), 0) then
    raise exception 'upload_invalid' using errcode = '22023';
  end if;
  insert into atum.messages (
    conversation_id, sender_type, sender_id, content, metadata,
    reply_to_message_id, client_message_id, request_fingerprint
  ) values (
    target_conversation_id, 'user', actor_user_id::text, message_content,
    jsonb_build_object('locale', message_locale, 'client_message_id', requested_client_message_id),
    target_reply_to_message_id, requested_client_message_id, normalized_request_fingerprint
  ) returning * into created;
  update atum.messaging_attachments set message_id = created.id, updated_at = now()
  where id = any(coalesce(target_attachment_ids, '{}'::uuid[]));
  return jsonb_build_object('message', atum.desktop_message_json(created.id), 'replayed', false);
end;
$$;

create function atum.desktop_edit_message(
  actor_user_id uuid,
  target_message_id uuid,
  message_content text,
  expected_message_version integer,
  requested_operation_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  operation atum.desktop_messaging_operations%rowtype;
  message atum.messages%rowtype;
  result jsonb;
begin
  if actor_user_id is null or requested_operation_id is null
    or expected_message_version < 1 or char_length(btrim(coalesce(message_content, ''))) = 0
    or char_length(message_content) > 20000 or normalized_request_fingerprint !~ '^[0-9a-f]{64}$'
  then raise exception 'invalid_request' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('desktop-operation:' || actor_user_id::text || ':' || requested_operation_id::text, 0));
  select * into operation from atum.desktop_messaging_operations candidate
  where candidate.actor_user_id = desktop_edit_message.actor_user_id
    and candidate.operation_id = requested_operation_id;
  if found then
    if operation.operation_kind <> 'edit_message' or operation.request_fingerprint <> normalized_request_fingerprint then
      raise exception 'idempotency_conflict' using errcode = '23505';
    end if;
    return operation.result || jsonb_build_object('replayed', true);
  end if;
  select * into message from atum.messages candidate where candidate.id = target_message_id for update;
  if message.id is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  if message.sender_type <> 'user' or message.sender_id <> actor_user_id::text
    or not atum.desktop_is_conversation_member(actor_user_id, message.conversation_id)
  then raise exception 'forbidden' using errcode = '42501'; end if;
  if message.recalled_at is not null then raise exception 'version_conflict' using errcode = '40001'; end if;
  if message.version <> expected_message_version then raise exception 'version_conflict' using errcode = '40001'; end if;
  insert into atum.message_edit_history (message_id, version, content, edited_by_user_id)
  values (message.id, message.version, message.content, actor_user_id);
  update atum.messages set content = message_content, version = version + 1, edited_at = now()
  where id = message.id;
  result := jsonb_build_object('message', atum.desktop_message_json(message.id), 'replayed', false);
  insert into atum.desktop_messaging_operations values (
    actor_user_id, requested_operation_id, 'edit_message', normalized_request_fingerprint, result, now()
  );
  return result;
end;
$$;

create function atum.desktop_forward_message(
  actor_user_id uuid,
  source_message_id uuid,
  target_conversation_id uuid,
  requested_client_message_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  source atum.messages%rowtype;
  existing atum.messages%rowtype;
  created atum.messages%rowtype;
begin
  if not atum.desktop_is_conversation_member(actor_user_id, target_conversation_id) then
    raise exception 'forbidden' using errcode = '42501'; end if;
  select * into source from atum.messages candidate where candidate.id = source_message_id;
  if source.id is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  if source.recalled_at is not null or source.conversation_id = target_conversation_id then
    raise exception 'feature_unavailable' using errcode = 'P0001'; end if;
  if not atum.desktop_is_conversation_member(actor_user_id, source.conversation_id) then
    raise exception 'forbidden' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'desktop-message:' || actor_user_id::text || ':' || target_conversation_id::text || ':' || requested_client_message_id::text, 0
  ));
  select * into existing from atum.messages message
  where message.conversation_id = target_conversation_id
    and message.sender_type = 'user' and message.sender_id = actor_user_id::text
    and message.client_message_id = requested_client_message_id;
  if found then
    if existing.request_fingerprint is distinct from normalized_request_fingerprint
      or existing.forwarded_from_message_id is distinct from source_message_id
    then raise exception 'idempotency_conflict' using errcode = '23505'; end if;
    return jsonb_build_object('message', atum.desktop_message_json(existing.id), 'replayed', true);
  end if;
  insert into atum.messages (
    conversation_id, sender_type, sender_id, content, metadata,
    forwarded_from_message_id, client_message_id, request_fingerprint
  ) values (
    target_conversation_id, 'user', actor_user_id::text, source.content,
    jsonb_build_object('locale', coalesce(source.metadata ->> 'locale', 'vi'),
      'client_message_id', requested_client_message_id),
    source_message_id, requested_client_message_id, normalized_request_fingerprint
  ) returning * into created;
  return jsonb_build_object('message', atum.desktop_message_json(created.id), 'replayed', false);
end;
$$;

create function atum.desktop_recall_message(
  actor_user_id uuid,
  target_message_id uuid,
  expected_message_version integer,
  requested_operation_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  operation atum.desktop_messaging_operations%rowtype;
  message atum.messages%rowtype;
  result jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('desktop-operation:' || actor_user_id::text || ':' || requested_operation_id::text, 0));
  select * into operation from atum.desktop_messaging_operations candidate
  where candidate.actor_user_id = desktop_recall_message.actor_user_id
    and candidate.operation_id = requested_operation_id;
  if found then
    if operation.operation_kind <> 'recall_message' or operation.request_fingerprint <> normalized_request_fingerprint then
      raise exception 'idempotency_conflict' using errcode = '23505'; end if;
    return operation.result || jsonb_build_object('replayed', true);
  end if;
  select * into message from atum.messages candidate where candidate.id = target_message_id for update;
  if message.id is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  if message.sender_type <> 'user' or message.sender_id <> actor_user_id::text
    or not atum.desktop_is_conversation_member(actor_user_id, message.conversation_id)
  then raise exception 'forbidden' using errcode = '42501'; end if;
  if message.version <> expected_message_version then raise exception 'version_conflict' using errcode = '40001'; end if;
  if message.recalled_at is null then
    update atum.messages set content = '', recalled_at = now(), version = version + 1 where id = message.id;
  end if;
  result := jsonb_build_object('message', atum.desktop_message_json(message.id), 'replayed', false);
  insert into atum.desktop_messaging_operations values (
    actor_user_id, requested_operation_id, 'recall_message', normalized_request_fingerprint, result, now()
  );
  return result;
end;
$$;

create function atum.desktop_put_reaction(
  actor_user_id uuid,
  target_message_id uuid,
  reaction_emoji text,
  should_exist boolean,
  requested_operation_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  operation atum.desktop_messaging_operations%rowtype;
  message_conversation_id uuid;
  reaction atum.message_reactions%rowtype;
  result jsonb;
begin
  if char_length(reaction_emoji) not between 1 and 16 then raise exception 'invalid_request' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('desktop-operation:' || actor_user_id::text || ':' || requested_operation_id::text, 0));
  select * into operation from atum.desktop_messaging_operations candidate
  where candidate.actor_user_id = desktop_put_reaction.actor_user_id
    and candidate.operation_id = requested_operation_id;
  if found then
    if operation.operation_kind <> (case when should_exist then 'put_reaction' else 'delete_reaction' end)
      or operation.request_fingerprint <> normalized_request_fingerprint
    then raise exception 'idempotency_conflict' using errcode = '23505'; end if;
    return operation.result || jsonb_build_object('replayed', true);
  end if;
  select candidate.conversation_id into message_conversation_id
  from atum.messages candidate where candidate.id = target_message_id;
  if message_conversation_id is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  if not atum.desktop_is_conversation_member(actor_user_id, message_conversation_id) then
    raise exception 'forbidden' using errcode = '42501'; end if;
  if should_exist then
    insert into atum.message_reactions (message_id, user_id, emoji)
    values (target_message_id, actor_user_id, reaction_emoji)
    on conflict (message_id, user_id, emoji) do update set emoji = excluded.emoji
    returning * into reaction;
    result := jsonb_build_object('reaction', jsonb_build_object(
      'id', reaction.id, 'message_id', reaction.message_id, 'user_id', reaction.user_id,
      'emoji', reaction.emoji, 'created_at', reaction.created_at
    ), 'replayed', false);
  else
    delete from atum.message_reactions candidate
    where candidate.message_id = target_message_id
      and candidate.user_id = desktop_put_reaction.actor_user_id
      and candidate.emoji = reaction_emoji;
    result := jsonb_build_object('removed', true, 'replayed', false);
  end if;
  insert into atum.desktop_messaging_operations values (
    actor_user_id, requested_operation_id,
    (case when should_exist then 'put_reaction' else 'delete_reaction' end),
    normalized_request_fingerprint, result, now()
  );
  return result;
end;
$$;

create function atum.desktop_mark_read(
  actor_user_id uuid,
  target_conversation_id uuid,
  through_message_id uuid,
  requested_operation_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  operation atum.desktop_messaging_operations%rowtype;
  participant atum.conversation_participants%rowtype;
  target_message atum.messages%rowtype;
  current_message atum.messages%rowtype;
  result jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('desktop-operation:' || actor_user_id::text || ':' || requested_operation_id::text, 0));
  select * into operation from atum.desktop_messaging_operations candidate
  where candidate.actor_user_id = desktop_mark_read.actor_user_id
    and candidate.operation_id = requested_operation_id;
  if found then
    if operation.operation_kind <> 'mark_read' or operation.request_fingerprint <> normalized_request_fingerprint
    then raise exception 'idempotency_conflict' using errcode = '23505'; end if;
    return operation.result || jsonb_build_object('replayed', true);
  end if;
  select * into participant from atum.conversation_participants candidate
  where candidate.conversation_id = target_conversation_id and candidate.user_id = actor_user_id for update;
  if participant.id is null or not atum.desktop_is_conversation_member(actor_user_id, target_conversation_id)
  then raise exception 'forbidden' using errcode = '42501'; end if;
  select * into target_message from atum.messages candidate
  where candidate.id = through_message_id and candidate.conversation_id = target_conversation_id;
  if target_message.id is null then raise exception 'invalid_request' using errcode = '22023'; end if;
  if participant.last_read_message_id is not null then
    select * into current_message from atum.messages where id = participant.last_read_message_id;
  end if;
  if current_message.id is null or (target_message.created_at, target_message.id) > (current_message.created_at, current_message.id) then
    update atum.conversation_participants set last_read_message_id = target_message.id, read_at = now()
    where id = participant.id returning * into participant;
    perform atum.desktop_append_messaging_change(target_conversation_id, 'read_state', 'upsert', actor_user_id::text,
      jsonb_build_object('last_read_message_id', participant.last_read_message_id, 'read_at', participant.read_at));
  end if;
  result := jsonb_build_object('read_state', jsonb_build_object(
    'conversation_id', target_conversation_id,
    'last_read_message_id', participant.last_read_message_id,
    'read_at', participant.read_at
  ), 'replayed', false);
  insert into atum.desktop_messaging_operations values (
    actor_user_id, requested_operation_id, 'mark_read', normalized_request_fingerprint, result, now()
  );
  return result;
end;
$$;

create function atum.desktop_set_conversation_state(
  actor_user_id uuid,
  target_conversation_id uuid,
  archived boolean,
  muted boolean,
  pinned boolean,
  requested_operation_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  operation atum.desktop_messaging_operations%rowtype;
  state atum.conversation_personal_state%rowtype;
  result jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('desktop-operation:' || actor_user_id::text || ':' || requested_operation_id::text, 0));
  select * into operation from atum.desktop_messaging_operations candidate
  where candidate.actor_user_id = desktop_set_conversation_state.actor_user_id
    and candidate.operation_id = requested_operation_id;
  if found then
    if operation.operation_kind <> 'conversation_state' or operation.request_fingerprint <> normalized_request_fingerprint
    then raise exception 'idempotency_conflict' using errcode = '23505'; end if;
    return operation.result || jsonb_build_object('replayed', true);
  end if;
  if not atum.desktop_is_conversation_member(actor_user_id, target_conversation_id) then
    raise exception 'forbidden' using errcode = '42501'; end if;
  insert into atum.conversation_personal_state (
    conversation_id, user_id, archived_at, muted_at, pinned_at, updated_at
  ) values (
    target_conversation_id, actor_user_id,
    case when archived then now() else null end,
    case when muted then now() else null end,
    case when pinned then now() else null end, now()
  ) on conflict (conversation_id, user_id) do update set
    archived_at = excluded.archived_at, muted_at = excluded.muted_at,
    pinned_at = excluded.pinned_at, updated_at = now()
  returning * into state;
  perform atum.desktop_append_messaging_change(target_conversation_id, 'participant', 'upsert', actor_user_id::text,
    jsonb_build_object('archived', state.archived_at is not null, 'muted', state.muted_at is not null, 'pinned', state.pinned_at is not null));
  result := jsonb_build_object('conversation_state', jsonb_build_object(
    'conversation_id', target_conversation_id, 'archived', state.archived_at is not null,
    'muted', state.muted_at is not null, 'pinned', state.pinned_at is not null,
    'updated_at', state.updated_at
  ), 'replayed', false);
  insert into atum.desktop_messaging_operations values (
    actor_user_id, requested_operation_id, 'conversation_state', normalized_request_fingerprint, result, now()
  );
  return result;
end;
$$;

create function atum.desktop_create_attachment(
  actor_user_id uuid,
  requested_client_attachment_id uuid,
  requested_filename text,
  requested_content_type text,
  requested_byte_size bigint,
  requested_sha256 text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  existing atum.messaging_attachments%rowtype;
  created atum.messaging_attachments%rowtype;
begin
  if actor_user_id is null or requested_client_attachment_id is null
    or char_length(requested_filename) not between 1 and 255
    or char_length(requested_content_type) not between 1 and 255
    or requested_byte_size not between 0 and 2147483648
    or requested_sha256 !~ '^[0-9a-f]{64}$'
  then raise exception 'invalid_request' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('desktop-attachment:' || actor_user_id::text || ':' || requested_client_attachment_id::text, 0));
  select * into existing from atum.messaging_attachments candidate
  where candidate.uploader_user_id = desktop_create_attachment.actor_user_id
    and candidate.client_attachment_id = requested_client_attachment_id;
  if found then
    if existing.filename <> requested_filename or existing.content_type <> requested_content_type
      or existing.byte_size <> requested_byte_size or existing.sha256 <> requested_sha256
    then raise exception 'idempotency_conflict' using errcode = '23505'; end if;
    return jsonb_build_object('attachment_id', existing.id, 'storage_bucket', existing.storage_bucket,
      'storage_path', existing.storage_path, 'replayed', true);
  end if;
  insert into atum.messaging_attachments (
    uploader_user_id, client_attachment_id, filename, content_type, byte_size, sha256, storage_path
  ) values (
    actor_user_id, requested_client_attachment_id, requested_filename, requested_content_type,
    requested_byte_size, requested_sha256,
    actor_user_id::text || '/' || gen_random_uuid()::text
  ) returning * into created;
  return jsonb_build_object('attachment_id', created.id, 'storage_bucket', created.storage_bucket,
    'storage_path', created.storage_path, 'replayed', false);
end;
$$;

create function atum.desktop_complete_attachment(
  actor_user_id uuid,
  target_attachment_id uuid,
  observed_byte_size bigint,
  observed_content_type text,
  observed_sha256 text,
  requested_operation_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  operation atum.desktop_messaging_operations%rowtype;
  attachment atum.messaging_attachments%rowtype;
  result jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('desktop-operation:' || actor_user_id::text || ':' || requested_operation_id::text, 0));
  select * into operation from atum.desktop_messaging_operations candidate
  where candidate.actor_user_id = desktop_complete_attachment.actor_user_id
    and candidate.operation_id = requested_operation_id;
  if found then
    if operation.operation_kind <> 'complete_attachment' or operation.request_fingerprint <> normalized_request_fingerprint
    then raise exception 'idempotency_conflict' using errcode = '23505'; end if;
    return operation.result || jsonb_build_object('replayed', true);
  end if;
  select * into attachment from atum.messaging_attachments candidate
  where candidate.id = target_attachment_id and candidate.uploader_user_id = actor_user_id for update;
  if attachment.id is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  if attachment.byte_size <> observed_byte_size or attachment.content_type <> observed_content_type
    or attachment.sha256 <> observed_sha256
  then
    update atum.messaging_attachments set status = 'failed', updated_at = now() where id = attachment.id;
    raise exception 'upload_invalid' using errcode = '22023';
  end if;
  update atum.messaging_attachments set status = 'ready', verified_at = now(), updated_at = now()
  where id = attachment.id returning * into attachment;
  result := jsonb_build_object('attachment', jsonb_build_object(
    'id', attachment.id, 'filename', attachment.filename, 'content_type', attachment.content_type,
    'byte_size', attachment.byte_size, 'sha256', attachment.sha256,
    'status', attachment.status, 'created_at', attachment.created_at,
    'verified_at', attachment.verified_at
  ), 'replayed', false);
  insert into atum.desktop_messaging_operations values (
    actor_user_id, requested_operation_id, 'complete_attachment', normalized_request_fingerprint, result, now()
  );
  return result;
end;
$$;

create function atum.desktop_cancel_attachment(
  actor_user_id uuid,
  target_attachment_id uuid,
  requested_operation_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  operation atum.desktop_messaging_operations%rowtype;
  attachment atum.messaging_attachments%rowtype;
  result jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('desktop-operation:' || actor_user_id::text || ':' || requested_operation_id::text, 0));
  select * into operation from atum.desktop_messaging_operations candidate
  where candidate.actor_user_id = desktop_cancel_attachment.actor_user_id
    and candidate.operation_id = requested_operation_id;
  if found then
    if operation.operation_kind <> 'cancel_attachment' or operation.request_fingerprint <> normalized_request_fingerprint
    then raise exception 'idempotency_conflict' using errcode = '23505'; end if;
    return operation.result || jsonb_build_object('replayed', true);
  end if;
  select * into attachment from atum.messaging_attachments candidate
  where candidate.id = target_attachment_id and candidate.uploader_user_id = actor_user_id for update;
  if attachment.id is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  if attachment.message_id is not null or attachment.status = 'ready' then
    raise exception 'feature_unavailable' using errcode = 'P0001'; end if;
  update atum.messaging_attachments set status = 'cancelled', updated_at = now()
  where id = attachment.id;
  result := jsonb_build_object('removed', true, 'replayed', false,
    'storage_bucket', attachment.storage_bucket, 'storage_path', attachment.storage_path);
  insert into atum.desktop_messaging_operations values (
    actor_user_id, requested_operation_id, 'cancel_attachment', normalized_request_fingerprint, result, now()
  );
  return result;
end;
$$;

create function atum.desktop_sync(
  actor_user_id uuid,
  requested_cursor uuid,
  requested_limit integer
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  after_change bigint := 0;
  next_change bigint;
  next_token uuid;
  changes jsonb;
  more boolean;
begin
  if requested_limit not between 1 and 500 then raise exception 'invalid_request' using errcode = '22023'; end if;
  if requested_cursor is not null then
    select (position ->> 'change_id')::bigint into after_change
    from atum.desktop_messaging_cursors candidate
    where candidate.token = requested_cursor
      and candidate.user_id = desktop_sync.actor_user_id
      and candidate.cursor_kind = 'sync' and candidate.expires_at > now();
    if not found then raise exception 'sync_cursor_expired' using errcode = 'P0001'; end if;
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'change_id', source.change_id::text, 'entity', source.entity, 'operation', source.operation,
    'entity_id', source.entity_id, 'conversation_id', source.conversation_id,
    'value', source.value, 'occurred_at', source.occurred_at
  ) order by source.change_id), '[]'::jsonb), max(source.change_id)
  into changes, next_change
  from (
    select * from atum.messaging_change_ledger candidate
    where candidate.user_id = desktop_sync.actor_user_id and candidate.change_id > after_change
    order by candidate.change_id limit requested_limit
  ) source;
  next_change := coalesce(next_change, after_change);
  select exists (
    select 1 from atum.messaging_change_ledger candidate
    where candidate.user_id = desktop_sync.actor_user_id and candidate.change_id > next_change
  ) into more;
  insert into atum.desktop_messaging_cursors (user_id, cursor_kind, position)
  values (actor_user_id, 'sync', jsonb_build_object('change_id', next_change))
  returning token into next_token;
  return jsonb_build_object('changes', changes, 'next_cursor_token', next_token,
    'has_more', more, 'server_time', now());
end;
$$;

-- Only the hosted server may execute the desktop authority functions.
revoke all on function atum.desktop_resolve_login_email(text) from public, anon, authenticated, service_role;
revoke all on function atum.desktop_is_conversation_member(uuid, uuid) from public, anon, authenticated;
revoke all on function atum.desktop_message_json(uuid) from public, anon, authenticated;
revoke all on function atum.desktop_search_messages(uuid, text, uuid, text, timestamptz, uuid, integer) from public, anon, authenticated;
revoke all on function atum.desktop_append_messaging_change(uuid, text, text, text, jsonb) from public, anon, authenticated;
revoke all on function atum.desktop_send_message(uuid, uuid, uuid, text, text, uuid, uuid[], text) from public, anon, authenticated;
revoke all on function atum.desktop_edit_message(uuid, uuid, text, integer, uuid, text) from public, anon, authenticated;
revoke all on function atum.desktop_forward_message(uuid, uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function atum.desktop_recall_message(uuid, uuid, integer, uuid, text) from public, anon, authenticated;
revoke all on function atum.desktop_put_reaction(uuid, uuid, text, boolean, uuid, text) from public, anon, authenticated;
revoke all on function atum.desktop_mark_read(uuid, uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function atum.desktop_set_conversation_state(uuid, uuid, boolean, boolean, boolean, uuid, text) from public, anon, authenticated;
revoke all on function atum.desktop_create_attachment(uuid, uuid, text, text, bigint, text) from public, anon, authenticated;
revoke all on function atum.desktop_complete_attachment(uuid, uuid, bigint, text, text, uuid, text) from public, anon, authenticated;
revoke all on function atum.desktop_cancel_attachment(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function atum.desktop_sync(uuid, uuid, integer) from public, anon, authenticated;

grant execute on function atum.desktop_is_conversation_member(uuid, uuid) to service_role;
grant execute on function atum.desktop_resolve_login_email(text) to service_role;
grant execute on function atum.desktop_message_json(uuid) to service_role;
grant execute on function atum.desktop_search_messages(uuid, text, uuid, text, timestamptz, uuid, integer) to service_role;
grant execute on function atum.desktop_append_messaging_change(uuid, text, text, text, jsonb) to service_role;
grant execute on function atum.desktop_send_message(uuid, uuid, uuid, text, text, uuid, uuid[], text) to service_role;
grant execute on function atum.desktop_edit_message(uuid, uuid, text, integer, uuid, text) to service_role;
grant execute on function atum.desktop_forward_message(uuid, uuid, uuid, uuid, text) to service_role;
grant execute on function atum.desktop_recall_message(uuid, uuid, integer, uuid, text) to service_role;
grant execute on function atum.desktop_put_reaction(uuid, uuid, text, boolean, uuid, text) to service_role;
grant execute on function atum.desktop_mark_read(uuid, uuid, uuid, uuid, text) to service_role;
grant execute on function atum.desktop_set_conversation_state(uuid, uuid, boolean, boolean, boolean, uuid, text) to service_role;
grant execute on function atum.desktop_create_attachment(uuid, uuid, text, text, bigint, text) to service_role;
grant execute on function atum.desktop_complete_attachment(uuid, uuid, bigint, text, text, uuid, text) to service_role;
grant execute on function atum.desktop_cancel_attachment(uuid, uuid, uuid, text) to service_role;
grant execute on function atum.desktop_sync(uuid, uuid, integer) to service_role;
