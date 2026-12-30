create unique index conversations_user_specialist_unique
  on atum.conversations (user_id, specialist)
  where specialist is not null;

create function atum.ensure_specialist_conversation(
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

  insert into atum.conversations (user_id, specialist)
  values (owner_id, lower(trim(specialist_id)))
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
  on conflict (conversation_id, user_id, specialist) do nothing;

  insert into atum.conversation_participants
    (conversation_id, participant_type, specialist, display_name)
  values (result_id, 'specialist', lower(trim(specialist_id)), specialist_name)
  on conflict (conversation_id, user_id, specialist) do nothing;

  return result_id;
end;
$$;

revoke all on function atum.ensure_specialist_conversation(uuid, text, text) from public;
grant execute on function atum.ensure_specialist_conversation(uuid, text, text) to service_role;

create table atum.specialist_interest (
  user_id uuid not null references auth.users (id) on delete cascade,
  specialist text not null,
  created_at timestamptz not null default now(),
  primary key (user_id, specialist),
  constraint specialist_interest_specialist_not_blank check (char_length(trim(specialist)) > 0)
);

alter table atum.specialist_interest enable row level security;

create policy "users select own specialist interest"
  on atum.specialist_interest for select
  using ((select auth.uid()) = user_id);

create policy "users insert own specialist interest"
  on atum.specialist_interest for insert
  with check ((select auth.uid()) = user_id);

create policy "users delete own specialist interest"
  on atum.specialist_interest for delete
  using ((select auth.uid()) = user_id);

grant select, insert, delete on atum.specialist_interest to authenticated;
grant all on atum.specialist_interest to service_role;
