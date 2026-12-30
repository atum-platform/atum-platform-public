create table atum.handles (
  user_id uuid primary key references auth.users (id) on delete cascade,
  handle text not null,
  display_name text not null,
  phone_discoverable boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint handles_handle_format check (handle = lower(handle) and handle ~ '^[a-z0-9][a-z0-9-]{2,31}$'),
  constraint handles_handle_unique unique (handle),
  constraint handles_display_name_length check (char_length(trim(display_name)) between 1 and 80)
);

create table atum.contacts (
  owner_user_id uuid not null references auth.users (id) on delete cascade,
  contact_user_id uuid not null references auth.users (id) on delete cascade,
  alias text,
  created_at timestamptz not null default now(),
  primary key (owner_user_id, contact_user_id),
  constraint contacts_not_self check (owner_user_id <> contact_user_id),
  constraint contacts_alias_length check (alias is null or char_length(trim(alias)) between 1 and 80)
);

create table atum.invites (
  id uuid primary key default gen_random_uuid(),
  inviter_user_id uuid not null references auth.users (id) on delete cascade,
  token text not null unique,
  kind text not null default 'personal' check (kind = 'personal'),
  max_uses integer not null default 0 check (max_uses >= 0),
  use_count integer not null default 0 check (use_count >= 0 and (max_uses = 0 or use_count <= max_uses)),
  expires_at timestamptz,
  created_at timestamptz not null default now(),
  constraint invites_token_entropy check (char_length(token) >= 32)
);

create table atum.invite_redemptions (
  invite_id uuid not null references atum.invites (id) on delete cascade,
  redeemer_user_id uuid not null references auth.users (id) on delete cascade,
  conversation_id uuid not null references atum.conversations (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (invite_id, redeemer_user_id)
);

create index contacts_contact_user_id_idx on atum.contacts (contact_user_id);
create index invites_inviter_user_id_idx on atum.invites (inviter_user_id);
create index invites_inviter_created_at_idx on atum.invites (inviter_user_id, created_at desc);

create trigger handles_set_updated_at
  before update on atum.handles
  for each row execute function atum.set_updated_at();

alter table atum.handles enable row level security;
alter table atum.contacts enable row level security;
alter table atum.invites enable row level security;
alter table atum.invite_redemptions enable row level security;

create policy "users select own handle"
  on atum.handles for select
  using ((select auth.uid()) = user_id);
create policy "users insert own handle"
  on atum.handles for insert
  with check ((select auth.uid()) = user_id);
create policy "users update own handle"
  on atum.handles for update
  using ((select auth.uid()) = user_id)
  with check ((select auth.uid()) = user_id);
create policy "users delete own handle"
  on atum.handles for delete
  using ((select auth.uid()) = user_id);

create policy "users select own contacts"
  on atum.contacts for select
  using ((select auth.uid()) = owner_user_id);
create policy "users insert own contacts"
  on atum.contacts for insert
  with check ((select auth.uid()) = owner_user_id);
create policy "users update own contacts"
  on atum.contacts for update
  using ((select auth.uid()) = owner_user_id)
  with check ((select auth.uid()) = owner_user_id);
create policy "users delete own contacts"
  on atum.contacts for delete
  using ((select auth.uid()) = owner_user_id);

create policy "inviters select own invites"
  on atum.invites for select
  using ((select auth.uid()) = inviter_user_id);
create policy "inviters insert own invites"
  on atum.invites for insert
  with check ((select auth.uid()) = inviter_user_id);
create policy "inviters update own invites"
  on atum.invites for update
  using ((select auth.uid()) = inviter_user_id)
  with check ((select auth.uid()) = inviter_user_id);
create policy "inviters delete own invites"
  on atum.invites for delete
  using ((select auth.uid()) = inviter_user_id);

create policy "invite participants select redemptions"
  on atum.invite_redemptions for select
  using (
    (select auth.uid()) = redeemer_user_id
    or exists (
      select 1 from atum.invites invite
      where invite.id = invite_id
        and invite.inviter_user_id = (select auth.uid())
    )
  );

create function atum.lookup_handle(query text)
returns table (user_id uuid, display_name text, handle text)
language sql
stable
security definer
set search_path = ''
as $$
  select h.user_id, h.display_name, h.handle
  from atum.handles h
  where h.handle = lower(trim(query))
  limit 1;
$$;

create function atum.lookup_phone(query text)
returns table (user_id uuid, display_name text, handle text)
language sql
stable
security definer
set search_path = ''
as $$
  select h.user_id, h.display_name, h.handle
  from auth.users u
  join atum.handles h on h.user_id = u.id
  where u.phone = query
    and h.phone_discoverable
  limit 1;
$$;

create function atum.redeem_personal_invite(invite_token text, redeemer_id uuid)
returns table (status text, conversation_id uuid)
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_invite atum.invites%rowtype;
  existing_conversation uuid;
  inviter_name text;
  redeemer_name text;
begin
  select * into target_invite
  from atum.invites
  where token = invite_token
  for update;

  if not found then return query select 'not_found'::text, null::uuid; return; end if;
  if target_invite.inviter_user_id = redeemer_id then return query select 'self'::text, null::uuid; return; end if;

  select r.conversation_id into existing_conversation
  from atum.invite_redemptions r
  where r.invite_id = target_invite.id and r.redeemer_user_id = redeemer_id;
  if existing_conversation is not null then
    return query select 'redeemed'::text, existing_conversation;
    return;
  end if;

  if target_invite.expires_at is not null and target_invite.expires_at <= now() then
    return query select 'expired'::text, null::uuid; return;
  end if;
  if target_invite.max_uses > 0 and target_invite.use_count >= target_invite.max_uses then
    return query select 'exhausted'::text, null::uuid; return;
  end if;

  perform pg_advisory_xact_lock(hashtextextended(
    least(target_invite.inviter_user_id::text, redeemer_id::text) || ':' ||
    greatest(target_invite.inviter_user_id::text, redeemer_id::text), 0
  ));

  select cp1.conversation_id into existing_conversation
  from atum.conversation_participants cp1
  join atum.conversation_participants cp2 on cp2.conversation_id = cp1.conversation_id
  where cp1.user_id = target_invite.inviter_user_id
    and cp2.user_id = redeemer_id
    and not exists (
      select 1 from atum.conversation_participants extra
      where extra.conversation_id = cp1.conversation_id
        and extra.id not in (cp1.id, cp2.id)
    )
  limit 1;

  select display_name into inviter_name from atum.handles where user_id = target_invite.inviter_user_id;
  select display_name into redeemer_name from atum.handles where user_id = redeemer_id;

  if existing_conversation is null then
    insert into atum.conversations (user_id) values (target_invite.inviter_user_id)
      returning id into existing_conversation;
    insert into atum.conversation_participants
      (conversation_id, participant_type, user_id, display_name)
    values
      (existing_conversation, 'user', target_invite.inviter_user_id, inviter_name),
      (existing_conversation, 'user', redeemer_id, redeemer_name);
  end if;

  insert into atum.contacts (owner_user_id, contact_user_id)
  values
    (target_invite.inviter_user_id, redeemer_id),
    (redeemer_id, target_invite.inviter_user_id)
  on conflict (owner_user_id, contact_user_id) do nothing;

  insert into atum.invite_redemptions (invite_id, redeemer_user_id, conversation_id)
  values (target_invite.id, redeemer_id, existing_conversation);
  update atum.invites set use_count = use_count + 1 where id = target_invite.id;

  return query select 'redeemed'::text, existing_conversation;
end;
$$;

create function atum.ensure_direct_conversation(owner_id uuid, contact_id uuid)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  result_id uuid;
  owner_name text;
  contact_name text;
begin
  if owner_id = contact_id then raise exception 'cannot create a conversation with self'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    least(owner_id::text, contact_id::text) || ':' || greatest(owner_id::text, contact_id::text), 0
  ));
  select cp1.conversation_id into result_id
  from atum.conversation_participants cp1
  join atum.conversation_participants cp2 on cp2.conversation_id = cp1.conversation_id
  where cp1.user_id = owner_id and cp2.user_id = contact_id
    and not exists (
      select 1 from atum.conversation_participants extra
      where extra.conversation_id = cp1.conversation_id and extra.id not in (cp1.id, cp2.id)
    )
  limit 1;
  if result_id is null then
    select display_name into owner_name from atum.handles where user_id = owner_id;
    select display_name into contact_name from atum.handles where user_id = contact_id;
    insert into atum.conversations (user_id) values (owner_id) returning id into result_id;
    insert into atum.conversation_participants
      (conversation_id, participant_type, user_id, display_name)
    values (result_id, 'user', owner_id, owner_name), (result_id, 'user', contact_id, contact_name);
  end if;
  return result_id;
end;
$$;

revoke all on function atum.lookup_handle(text) from public;
revoke all on function atum.lookup_phone(text) from public;
revoke all on function atum.redeem_personal_invite(text, uuid) from public;
revoke all on function atum.ensure_direct_conversation(uuid, uuid) from public;
grant execute on function atum.lookup_handle(text) to anon, authenticated;
grant execute on function atum.lookup_handle(text) to service_role;
grant execute on function atum.lookup_phone(text) to service_role;
grant execute on function atum.redeem_personal_invite(text, uuid) to service_role;
grant execute on function atum.ensure_direct_conversation(uuid, uuid) to service_role;

grant usage on schema atum to anon;
grant select, insert, update, delete on atum.handles to authenticated;
grant select, insert, update, delete on atum.contacts to authenticated;
grant select, insert, update, delete on atum.invites to authenticated;
grant select on atum.invite_redemptions to authenticated;
grant all on atum.handles, atum.contacts, atum.invites, atum.invite_redemptions to service_role;
