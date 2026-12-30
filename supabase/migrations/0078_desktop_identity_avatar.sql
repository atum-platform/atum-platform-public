-- Desktop identity avatar (atum.desktop-identity/1, avatar slice).
--
-- A person may set one profile photo. Objects live in a public-read bucket
-- (avatars are shown to every peer who can see the profile) under a
-- server-chosen path, are written only through a signed upload URL minted
-- after the service-only reservation below, and are bounded by the bucket's
-- own size and MIME limits. The stored `avatar_url` is the bucket's public
-- URL, written by the server at completion, so every projection — the desktop
-- identity block and the social profile — reads one column and no client
-- ever supplies a URL.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('atum-avatars-v1', 'atum-avatars-v1', true, 2097152, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update
set public = true,
    file_size_limit = excluded.file_size_limit,
    allowed_mime_types = excluded.allowed_mime_types;

-- No storage.objects policy: writes go through signed upload URLs only, and
-- public read is a bucket property, not a row policy.

alter table atum.handles
  add column avatar_storage_path text,
  add column avatar_url text,
  add column avatar_updated_at timestamptz;

create table atum.avatar_uploads (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  storage_bucket text not null default 'atum-avatars-v1',
  storage_path text not null unique,
  content_type text not null,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '2 hours',
  completed_at timestamptz,
  constraint avatar_uploads_content_type check (content_type in ('image/jpeg', 'image/png', 'image/webp'))
);

create index avatar_uploads_user_created_idx on atum.avatar_uploads(user_id, created_at desc);

alter table atum.avatar_uploads enable row level security;
revoke all on table atum.avatar_uploads from public, anon, authenticated;
grant select, insert, update, delete on atum.avatar_uploads to service_role;

create function atum.desktop_reserve_avatar_upload(target_user_id uuid, requested_content_type text)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  upload_id uuid := gen_random_uuid();
  extension text;
  reserved atum.avatar_uploads%rowtype;
begin
  if target_user_id is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;
  extension := case requested_content_type
    when 'image/jpeg' then 'jpg'
    when 'image/png' then 'png'
    when 'image/webp' then 'webp'
    else null
  end;
  if extension is null then
    raise exception 'upload_invalid' using errcode = '22023';
  end if;
  if not exists (select 1 from atum.handles where user_id = target_user_id) then
    raise exception 'identity_not_found' using errcode = 'P0002';
  end if;

  insert into atum.avatar_uploads(id, user_id, storage_path, content_type)
    values (upload_id, target_user_id, target_user_id::text || '/' || upload_id::text || '.' || extension, requested_content_type)
    returning * into reserved;
  return jsonb_build_object(
    'upload_id', reserved.id,
    'storage_bucket', reserved.storage_bucket,
    'storage_path', reserved.storage_path,
    'content_type', reserved.content_type,
    'expires_at', reserved.expires_at
  );
end;
$$;

-- Completion is the only path that changes the profile. It requires the
-- server's own observation of the stored object (type and size) and the
-- public URL the server derived; it returns the previous object path so the
-- caller can remove it after the row is durable.
create function atum.desktop_complete_avatar_upload(
  target_user_id uuid,
  target_upload_id uuid,
  public_url text,
  observed_content_type text,
  observed_byte_size bigint
)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  reserved atum.avatar_uploads%rowtype;
  previous_path text;
begin
  if target_user_id is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;
  select * into reserved from atum.avatar_uploads
    where id = target_upload_id and user_id = target_user_id for update;
  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
  if reserved.completed_at is not null or reserved.expires_at < now() then
    raise exception 'upload_invalid' using errcode = '22023';
  end if;
  if observed_content_type is distinct from reserved.content_type
     or public_url is null or public_url !~ '^https://' then
    raise exception 'upload_invalid' using errcode = '22023';
  end if;
  if observed_byte_size is null or observed_byte_size < 1 then
    raise exception 'upload_invalid' using errcode = '22023';
  end if;
  if observed_byte_size > 2097152 then
    raise exception 'payload_too_large' using errcode = '22023';
  end if;

  select avatar_storage_path into previous_path from atum.handles where user_id = target_user_id for update;
  if not found then
    raise exception 'identity_not_found' using errcode = 'P0002';
  end if;

  update atum.avatar_uploads set completed_at = now() where id = reserved.id;
  update atum.handles
    set avatar_storage_path = reserved.storage_path,
        avatar_url = public_url,
        avatar_updated_at = now()
    where user_id = target_user_id;
  return jsonb_build_object(
    'user', atum.desktop_identity_projection(target_user_id),
    'previous_storage_path', previous_path
  );
end;
$$;

create function atum.desktop_clear_avatar(target_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  previous_path text;
begin
  if target_user_id is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;
  select avatar_storage_path into previous_path from atum.handles where user_id = target_user_id for update;
  if not found then
    raise exception 'identity_not_found' using errcode = 'P0002';
  end if;
  update atum.handles
    set avatar_storage_path = null, avatar_url = null, avatar_updated_at = now()
    where user_id = target_user_id;
  return jsonb_build_object(
    'user', atum.desktop_identity_projection(target_user_id),
    'previous_storage_path', previous_path
  );
end;
$$;

-- The identity projection now carries the stored public URL.
create or replace function atum.desktop_identity_projection(target_user_id uuid)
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
    'avatar_url', h.avatar_url,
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

-- The social profile (atum.social/1) already declares `avatar`; it was
-- hard-coded null in 0073. Same function, same shape, the column filled in.
create or replace function atum.social_projection(actor_user_id uuid, peer_user_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  profile atum.handles%rowtype;
  pair_version bigint;
  actor_blocked boolean;
  peer_blocked boolean;
  actor_contact boolean;
  peer_contact boolean;
  state text;
  thread_id uuid;
begin
  select * into profile from atum.handles where user_id = peer_user_id;
  select version into pair_version
  from atum.social_pair_versions
  where left_user_id = least(actor_user_id, peer_user_id)
    and right_user_id = greatest(actor_user_id, peer_user_id);

  actor_blocked := exists (
    select 1 from atum.blocks
    where blocker_user_id = actor_user_id and blocked_user_id = peer_user_id
  );
  peer_blocked := exists (
    select 1 from atum.blocks
    where blocker_user_id = peer_user_id and blocked_user_id = actor_user_id
  );

  if profile.user_id is null
     or atum.social_account_epoch(peer_user_id) is null
     or peer_blocked then
    return jsonb_build_object(
      'availability', 'unavailable',
      'profile', null,
      'state', 'unavailable',
      'version', 0,
      'can_message', false,
      'direct_thread_id', null
    );
  end if;

  if actor_blocked then
    state := 'blocked_by_me';
  else
    actor_contact := exists (
      select 1 from atum.contacts
      where owner_user_id = actor_user_id and contact_user_id = peer_user_id
    );
    peer_contact := exists (
      select 1 from atum.contacts
      where owner_user_id = peer_user_id and contact_user_id = actor_user_id
    );
    state := case
      when actor_contact and peer_contact then 'connected'
      when actor_contact then 'outgoing_pending'
      when peer_contact then 'incoming_pending'
      else 'none'
    end;
  end if;

  thread_id := atum.social_direct_thread_id(actor_user_id, peer_user_id);
  return jsonb_build_object(
    'availability', 'available',
    'profile', jsonb_build_object(
      'profile_id', profile.social_profile_id,
      'display_name', profile.display_name,
      'handle', profile.handle,
      'verified', false,
      'avatar', profile.avatar_url
    ),
    'state', state,
    'version', coalesce(pair_version, 0),
    'can_message', state = 'connected' and thread_id is not null,
    'direct_thread_id', thread_id
  );
end;
$$;

revoke all on function atum.desktop_reserve_avatar_upload(uuid, text) from public, anon, authenticated, service_role;
revoke all on function atum.desktop_complete_avatar_upload(uuid, uuid, text, text, bigint) from public, anon, authenticated, service_role;
revoke all on function atum.desktop_clear_avatar(uuid) from public, anon, authenticated, service_role;
grant execute on function atum.desktop_reserve_avatar_upload(uuid, text) to service_role;
grant execute on function atum.desktop_complete_avatar_upload(uuid, uuid, text, text, bigint) to service_role;
grant execute on function atum.desktop_clear_avatar(uuid) to service_role;
