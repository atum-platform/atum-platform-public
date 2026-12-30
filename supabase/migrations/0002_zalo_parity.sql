alter table atum.messages
  add column recalled_at timestamptz,
  add column reply_to_message_id uuid references atum.messages (id) on delete set null,
  add column forwarded_from_message_id uuid references atum.messages (id) on delete set null;

create index messages_conversation_timeline_idx
  on atum.messages (conversation_id, created_at desc, id desc);
create index messages_reply_to_message_id_idx
  on atum.messages (reply_to_message_id)
  where reply_to_message_id is not null;

create function atum.validate_message_references()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.reply_to_message_id is not null and not exists (
    select 1
    from atum.messages referenced
    where referenced.id = new.reply_to_message_id
      and referenced.conversation_id = new.conversation_id
  ) then
    raise exception 'reply target must belong to the same conversation';
  end if;

  if new.forwarded_from_message_id is not null and not exists (
    select 1
    from atum.messages referenced
    where referenced.id = new.forwarded_from_message_id
      and referenced.conversation_id <> new.conversation_id
  ) then
    raise exception 'forward source must belong to a different conversation';
  end if;

  return new;
end;
$$;

create trigger messages_validate_references
  before insert or update of conversation_id, reply_to_message_id, forwarded_from_message_id
  on atum.messages
  for each row execute function atum.validate_message_references();

create table atum.message_reactions (
  id uuid primary key default gen_random_uuid(),
  message_id uuid not null references atum.messages (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  emoji text not null check (char_length(emoji) between 1 and 16),
  created_at timestamptz not null default now(),
  unique (message_id, user_id, emoji)
);

create index message_reactions_message_id_idx
  on atum.message_reactions (message_id);

alter table atum.message_reactions enable row level security;
alter table atum.message_reactions replica identity full;

create policy "participants select message reactions"
  on atum.message_reactions for select
  using (
    exists (
      select 1
      from atum.messages message
      where message.id = message_id
        and atum.is_conversation_participant(message.conversation_id)
    )
  );

create policy "users insert own message reactions"
  on atum.message_reactions for insert
  with check (
    (select auth.uid()) = user_id
    and exists (
      select 1
      from atum.messages message
      where message.id = message_id
        and atum.is_conversation_participant(message.conversation_id)
    )
  );

create policy "users delete own message reactions"
  on atum.message_reactions for delete
  using (
    (select auth.uid()) = user_id
    and exists (
      select 1
      from atum.messages message
      where message.id = message_id
        and atum.is_conversation_participant(message.conversation_id)
    )
  );

do $$
declare
  realtime_table text;
begin
  if exists (
    select 1
    from pg_catalog.pg_publication
    where pubname = 'supabase_realtime'
  ) then
    foreach realtime_table in array array['conversation_participants', 'message_reactions']
    loop
      if not exists (
        select 1
        from pg_catalog.pg_publication_tables
        where pubname = 'supabase_realtime'
          and schemaname = 'atum'
          and tablename = realtime_table
      ) then
        execute format('alter publication supabase_realtime add table atum.%I', realtime_table);
      end if;
    end loop;
  end if;
end;
$$;

-- Keep recall and forward provenance server-only even though the base migration
-- granted table-level INSERT before these columns existed.
revoke insert on atum.messages from authenticated;
grant insert (id, conversation_id, sender_type, sender_id, content, metadata, reply_to_message_id)
  on atum.messages to authenticated;

grant select, insert, delete on atum.message_reactions to authenticated;
grant all on atum.message_reactions to service_role;
