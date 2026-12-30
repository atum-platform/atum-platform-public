-- Desktop identity profile (atum.desktop-identity/1).
--
-- The bearer desktop plane cannot call the cookie-session handle routes, and no
-- endpoint let a person set their own display name: `ensureIdentity` re-synced
-- it from auth metadata on every session. This migration adds the
-- server-owned `display_name_customized` state, moves the rename logic into a
-- caller-explicit function shared by the authenticated RPC and a service-role
-- desktop RPC, adds a service-role display-name RPC with the same validation
-- posture, and one projection the desktop session and both mutations return.
--
-- Every new function is service_role only. Authenticated clients keep exactly
-- the access they had: `select` on `atum.handles` and `atum.rename_handle(text)`.

alter table atum.handles
  add column display_name_customized boolean not null default false;

-- One projection, so the session and every mutation reply carry identical
-- bytes. `next_handle_change_at` is derived here rather than exposing
-- `last_handle_change_at`; `avatar_url` is reserved for a later version.
create function atum.desktop_identity_projection(target_user_id uuid)
returns jsonb
language sql
security definer
stable
set search_path = ''
set timezone = 'UTC'
as $$
  select jsonb_build_object(
    'id', h.user_id,
    'display_name', h.display_name,
    'handle', h.handle,
    'avatar_url', null,
    'handle_customized', h.handle_customized,
    'next_handle_change_at',
      case
        when h.handle_customized
          and h.last_handle_change_at is not null
          and h.last_handle_change_at + interval '30 days' > now()
        then to_jsonb(h.last_handle_change_at + interval '30 days')
        else 'null'::jsonb
      end
  )
  from atum.handles h
  where h.user_id = target_user_id;
$$;

-- The rename rule with an explicit caller. Identical to the 0069 body except
-- that the subject is a parameter; the authenticated wrapper below supplies
-- auth.uid(), the desktop wrapper supplies the bearer-verified actor.
create function atum.rename_handle_for(caller uuid, new_handle text)
returns text
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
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

-- The 0069 authenticated RPC keeps its signature and grants; only its body
-- now delegates, so the two entry points cannot drift.
create or replace function atum.rename_handle(new_handle text)
returns text
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
begin
  return atum.rename_handle_for((select auth.uid()), new_handle);
end;
$$;

create function atum.desktop_rename_handle(target_user_id uuid, new_handle text)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
begin
  perform atum.rename_handle_for(target_user_id, new_handle);
  return atum.desktop_identity_projection(target_user_id);
end;
$$;

-- A person-owned display name. Once set here it is never re-synced from auth
-- metadata (`display_name_customized`). 1–80 visible characters, trimmed, no
-- control characters — the same bytes the client validated.
create function atum.desktop_update_display_name(target_user_id uuid, new_display_name text)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  requested text := btrim(new_display_name);
  updated integer;
begin
  if target_user_id is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;
  if requested is null
    or char_length(requested) < 1
    or char_length(requested) > 80
    or requested ~ '[\x00-\x1F\x7F]' then
    raise exception 'invalid' using errcode = '22023';
  end if;

  update atum.handles
    set display_name = requested, display_name_customized = true
    where user_id = target_user_id;
  get diagnostics updated = row_count;
  if updated = 0 then
    raise exception 'identity_not_found' using errcode = 'P0002';
  end if;
  return atum.desktop_identity_projection(target_user_id);
end;
$$;

revoke all on function atum.desktop_identity_projection(uuid) from public, anon, authenticated, service_role;
revoke all on function atum.rename_handle_for(uuid, text) from public, anon, authenticated, service_role;
revoke all on function atum.desktop_rename_handle(uuid, text) from public, anon, authenticated, service_role;
revoke all on function atum.desktop_update_display_name(uuid, text) from public, anon, authenticated, service_role;
grant execute on function atum.desktop_identity_projection(uuid) to service_role;
grant execute on function atum.desktop_rename_handle(uuid, text) to service_role;
grant execute on function atum.desktop_update_display_name(uuid, text) to service_role;
-- `rename_handle_for` is reachable only through the two definer wrappers.
