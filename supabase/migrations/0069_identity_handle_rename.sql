-- User-selected handles remain server-mediated. Authenticated clients can invoke
-- this bounded RPC, but cannot update handle rows or audit records directly.

alter table atum.handles
  add column last_handle_change_at timestamptz,
  add column handle_customized boolean not null default false;

create table atum.reserved_handles (
  handle text primary key,
  created_at timestamptz not null default now(),
  constraint reserved_handles_format check (
    handle = lower(handle) and handle ~ '^[a-z0-9][a-z0-9-]{2,31}$'
  )
);

insert into atum.reserved_handles(handle) values
  ('atum'), ('admin'), ('admins'), ('administrator'), ('administrators'),
  ('support'), ('atum-support'), ('help'), ('helpdesk'), ('moderator'), ('moderators'), ('mod'),
  ('moon'), ('andy'), ('ben'), ('taylor'), ('troly'), ('tro-ly'),
  ('api'), ('www'), ('root'), ('system'), ('official'), ('security'), ('abuse'), ('staff');

create table atum.handle_change_events (
  id bigint generated always as identity primary key,
  subject_id uuid not null references auth.users(id) on delete restrict,
  old_handle text not null,
  new_handle text not null,
  changed_at timestamptz not null default now()
);

create index handle_change_events_subject_changed_at_idx
  on atum.handle_change_events(subject_id, changed_at desc);

alter table atum.reserved_handles enable row level security;
alter table atum.handle_change_events enable row level security;

create function atum.rename_handle(new_handle text)
returns text
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  caller uuid := (select auth.uid());
  requested text := lower(trim(new_handle));
  current_row atum.handles%rowtype;
begin
  if caller is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;
  if new_handle is null or new_handle <> requested
    or requested !~ '^[a-z0-9][a-z0-9-]{2,31}$' then
    raise exception 'invalid' using errcode = '22023';
  end if;

  select * into current_row from atum.handles where user_id = caller for update;
  if not found then
    raise exception 'identity_not_found' using errcode = 'P0002';
  end if;
  if exists(select 1 from atum.reserved_handles where handle = requested) then
    raise exception 'reserved' using errcode = '22023';
  end if;
  if requested = current_row.handle then
    return requested;
  end if;
  if exists(select 1 from atum.handles where handle = requested and user_id <> caller) then
    raise exception 'taken' using errcode = '23505';
  end if;
  if current_row.handle_customized
    and current_row.last_handle_change_at > now() - interval '30 days' then
    raise exception 'cooldown' using errcode = '55000';
  end if;

  update atum.handles set handle = requested, handle_customized = true,
    last_handle_change_at = now() where user_id = caller;
  insert into atum.handle_change_events(subject_id, old_handle, new_handle)
    values(caller, current_row.handle, requested);
  return requested;
exception
  when unique_violation then
    raise exception 'taken' using errcode = '23505';
end;
$$;

revoke all on table atum.reserved_handles, atum.handle_change_events from public, anon, authenticated;
grant select, insert, update, delete on atum.reserved_handles to service_role;
grant select on atum.handle_change_events to service_role;
revoke all on function atum.rename_handle(text) from public, anon, authenticated, service_role;
grant execute on function atum.rename_handle(text) to authenticated, service_role;
