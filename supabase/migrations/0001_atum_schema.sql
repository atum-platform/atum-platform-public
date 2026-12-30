create schema if not exists atum;

create type atum.message_sender_type as enum ('user', 'specialist', 'assistant', 'human');
create type atum.participant_type as enum ('user', 'specialist');
create type atum.memory_category as enum (
  'career',
  'life_event',
  'preference',
  'relationship',
  'concern',
  'fact',
  'health',
  'spiritual'
);
create type atum.memory_sensitivity as enum ('normal', 'sensitive');
create type atum.introduction_status as enum ('offered', 'accepted', 'declined');

create table atum.conversations (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  specialist text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Participants are authoritative for delivery and membership. user_id and specialist
-- on conversations retain the requested owner/primary-specialist lookup shape.
create table atum.conversation_participants (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references atum.conversations (id) on delete cascade,
  participant_type atum.participant_type not null,
  user_id uuid references auth.users (id) on delete cascade,
  specialist text,
  display_name text,
  read_at timestamptz,
  created_at timestamptz not null default now(),
  check (
    (participant_type = 'user' and user_id is not null and specialist is null)
    or (participant_type = 'specialist' and user_id is null and specialist is not null)
  ),
  unique nulls not distinct (conversation_id, user_id, specialist)
);

create table atum.messages (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references atum.conversations (id) on delete cascade,
  sender_type atum.message_sender_type not null,
  sender_id text not null,
  content text not null,
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create table atum.memory_entries (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  content text not null,
  category atum.memory_category not null,
  sensitivity atum.memory_sensitivity not null,
  source_specialist text not null,
  source_kind text not null check (source_kind in ('inferred', 'user_stated')),
  source_date date not null,
  created_at timestamptz not null default now()
);

create table atum.introductions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  from_specialist text not null,
  to_specialist text not null,
  reason text not null,
  context_summary text not null,
  status atum.introduction_status not null default 'offered',
  offered_at timestamptz not null default now(),
  accepted_at timestamptz,
  first_turn_at timestamptz,
  second_session_at timestamptz,
  paid_at timestamptz
);

create index conversations_user_id_idx on atum.conversations (user_id);
create index conversation_participants_conversation_id_idx on atum.conversation_participants (conversation_id);
create index conversation_participants_user_id_idx on atum.conversation_participants (user_id) where user_id is not null;
create index messages_conversation_id_idx on atum.messages (conversation_id);
create index memory_entries_user_id_idx on atum.memory_entries (user_id);
create index introductions_user_id_idx on atum.introductions (user_id);

alter table atum.conversations enable row level security;
alter table atum.conversation_participants enable row level security;
alter table atum.messages enable row level security;
alter table atum.memory_entries enable row level security;
alter table atum.introductions enable row level security;

create function atum.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

create trigger conversations_set_updated_at
  before update on atum.conversations
  for each row execute function atum.set_updated_at();

create function atum.is_conversation_participant(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from atum.conversation_participants
    where conversation_id = target_conversation_id
      and user_id = (select auth.uid())
  );
$$;

revoke all on function atum.is_conversation_participant(uuid) from public;
grant execute on function atum.is_conversation_participant(uuid) to authenticated;

create policy "users select own conversations"
  on atum.conversations for select
  using (
    (select auth.uid()) = user_id
    or atum.is_conversation_participant(id)
  );
create policy "users insert own conversations"
  on atum.conversations for insert
  with check ((select auth.uid()) = user_id);
create policy "users update own conversations"
  on atum.conversations for update
  using (
    (select auth.uid()) = user_id
    or atum.is_conversation_participant(id)
  )
  with check (
    (select auth.uid()) = user_id
    or atum.is_conversation_participant(id)
  );
create policy "users delete own conversations"
  on atum.conversations for delete
  using (
    (select auth.uid()) = user_id
    or atum.is_conversation_participant(id)
  );

create policy "users select own participant records"
  on atum.conversation_participants for select
  using (atum.is_conversation_participant(conversation_id));
create policy "users insert their participant record"
  on atum.conversation_participants for insert
  with check (
    (select auth.uid()) = user_id
    and exists (
      select 1
      from atum.conversations c
      where c.id = conversation_id
        and c.user_id = (select auth.uid())
    )
  );
create policy "users update their participant read time"
  on atum.conversation_participants for update
  using ((select auth.uid()) = user_id)
  with check ((select auth.uid()) = user_id);
create policy "users delete their participant record"
  on atum.conversation_participants for delete
  using ((select auth.uid()) = user_id);

create policy "users select messages in own conversations"
  on atum.messages for select
  using (atum.is_conversation_participant(conversation_id));
create policy "users insert messages in own conversations"
  on atum.messages for insert
  with check (
    atum.is_conversation_participant(conversation_id)
    and sender_type = 'user'
    and sender_id = (select auth.uid())::text
  );

create policy "users select own memory"
  on atum.memory_entries for select
  using ((select auth.uid()) = user_id);
create policy "users insert own memory"
  on atum.memory_entries for insert
  with check ((select auth.uid()) = user_id);
create policy "users update own memory"
  on atum.memory_entries for update
  using ((select auth.uid()) = user_id)
  with check ((select auth.uid()) = user_id);
create policy "users delete own memory"
  on atum.memory_entries for delete
  using ((select auth.uid()) = user_id);

create policy "users select own introductions"
  on atum.introductions for select
  using ((select auth.uid()) = user_id);

do $$
begin
  if exists (
    select 1
    from pg_catalog.pg_publication
    where pubname = 'supabase_realtime'
  ) and not exists (
    select 1
    from pg_catalog.pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'atum'
      and tablename = 'messages'
  ) then
    alter publication supabase_realtime add table atum.messages;
  end if;
end;
$$;

grant usage on schema atum to authenticated;
grant select, insert, update, delete on atum.conversations to authenticated;
grant select, insert, delete on atum.conversation_participants to authenticated;
grant update (read_at) on atum.conversation_participants to authenticated;
grant select, insert on atum.messages to authenticated;
grant select, insert, update, delete on atum.memory_entries to authenticated;
grant select on atum.introductions to authenticated;
grant usage on schema atum to service_role;
grant all on all tables in schema atum to service_role;
