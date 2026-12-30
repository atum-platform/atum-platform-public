-- Private skill blobs and revisioned per-agent memory. Desktop identity remains
-- atum.assistants; the service-only RPC boundary receives the verified actor.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('assistant-skills', 'assistant-skills', false, 3145728, array['application/json'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

create table atum_private.assistant_skill_bundles (
  owner_user_id uuid not null references auth.users(id) on delete cascade,
  sha256 text not null check (sha256 ~ '^[a-f0-9]{64}$'),
  byte_size integer not null check (byte_size between 1 and 3145728),
  created_at timestamptz not null default now(),
  primary key (owner_user_id, sha256)
);
alter table atum_private.assistant_skill_bundles enable row level security;
revoke all on atum_private.assistant_skill_bundles from public, anon, authenticated, service_role;

create table atum_private.assistant_memory (
  assistant_id uuid primary key references atum.assistants(id) on delete cascade,
  revision bigint not null check (revision >= 1),
  enabled boolean not null default false,
  snapshot jsonb not null default '{"memory":[],"user":[]}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table atum_private.assistant_memory enable row level security;
revoke all on atum_private.assistant_memory from public, anon, authenticated, service_role;

create function atum_private.valid_assistant_memory(value jsonb)
returns boolean language plpgsql immutable set search_path = '' as $$
declare target text; entry jsonb; size integer := 0;
  trim_chars constant text := U&'\0009\000A\000B\000C\000D\0020\00A0\1680\2000\2001\2002\2003\2004\2005\2006\2007\2008\2009\200A\2028\2029\202F\205F\3000\FEFF';
begin
  if value is null or jsonb_typeof(value) <> 'object'
    or value - array['memory','user'] <> '{}'::jsonb
    or not value ?& array['memory','user'] then return false; end if;
  foreach target in array array['memory','user'] loop
    if jsonb_typeof(value->target) <> 'array' then return false; end if;
    if jsonb_array_length(value->target) > 512 then return false; end if;
    if (select count(distinct x) from jsonb_array_elements(value->target) x) <> jsonb_array_length(value->target) then return false; end if;
    size := size + greatest(0, jsonb_array_length(value->target) - 1) * 4;
    for entry in select jsonb_array_elements(value->target) loop
      if jsonb_typeof(entry) <> 'string' or btrim(entry #>> '{}', trim_chars) = '' or (entry #>> '{}') <> btrim(entry #>> '{}', trim_chars) then return false; end if;
      size := size + octet_length(entry #>> '{}');
      if size > 65536 then return false; end if;
    end loop;
  end loop;
  return true;
end;
$$;
revoke all on function atum_private.valid_assistant_memory(jsonb) from public, anon, authenticated, service_role;
alter table atum_private.assistant_memory add constraint assistant_memory_allowlist
  check (atum_private.valid_assistant_memory(snapshot));

create function atum.desktop_reserve_assistant_skill_bundle(
  target_user_id uuid, target_assistant_id uuid, content_sha256 text, content_bytes integer
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare a atum.assistants%rowtype; existing_size integer; total_bytes bigint;
begin
  select * into a from atum.assistants where id = target_assistant_id
    and owner_user_id = target_user_id and status = 'active' for update;
  if not found then raise exception 'assistant_not_found' using errcode = 'P0002'; end if;
  if content_sha256 is null or content_sha256 !~ '^[a-f0-9]{64}$'
    or content_bytes is null or content_bytes not between 1 and 3145728 then
    raise exception 'invalid_bundle' using errcode = '22023'; end if;
  -- All assistants of this owner share the same immutable cache/quota.
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(target_user_id::text, 118));
  select byte_size into existing_size from atum_private.assistant_skill_bundles
    where owner_user_id = target_user_id and sha256 = content_sha256;
  if found and existing_size <> content_bytes then
    raise exception 'invalid_bundle' using errcode = '22023';
  end if;
  if existing_size is null then
    select coalesce(sum(byte_size),0) into total_bytes from atum_private.assistant_skill_bundles
      where owner_user_id = target_user_id;
    if total_bytes + content_bytes > 134217728 then
      raise exception 'payload_too_large' using errcode = '54000'; end if;
    insert into atum_private.assistant_skill_bundles (owner_user_id,sha256,byte_size)
      values (target_user_id,content_sha256,content_bytes);
  end if;
  return jsonb_build_object('storage_path',target_user_id::text || '/' || content_sha256 || '.json');
end;
$$;

create function atum.desktop_read_assistant_skill_bundle(
  target_user_id uuid, target_assistant_id uuid, content_sha256 text
) returns jsonb language plpgsql security definer stable set search_path = '' as $$
begin
  if not exists (select 1 from atum.assistants where id = target_assistant_id
    and owner_user_id = target_user_id and status = 'active') then
    raise exception 'assistant_not_found' using errcode = 'P0002'; end if;
  if not exists (select 1 from atum_private.assistant_skill_bundles
    where owner_user_id = target_user_id and sha256 = content_sha256) then
    raise exception 'bundle_not_found' using errcode = 'P0002'; end if;
  return jsonb_build_object('storage_path',target_user_id::text || '/' || content_sha256 || '.json');
end;
$$;

create function atum.desktop_read_assistant_memory(target_user_id uuid, target_assistant_id uuid)
returns jsonb language plpgsql security definer stable set search_path = '' as $$
declare m atum_private.assistant_memory%rowtype;
begin
  if not exists (select 1 from atum.assistants where id = target_assistant_id
    and owner_user_id = target_user_id and status = 'active') then
    raise exception 'assistant_not_found' using errcode = 'P0002'; end if;
  select * into m from atum_private.assistant_memory where assistant_id = target_assistant_id;
  return jsonb_build_object('assistant_id',target_assistant_id,'revision',coalesce(m.revision,0),
    'enabled',coalesce(m.enabled,false),'snapshot',coalesce(m.snapshot,'{"memory":[],"user":[]}'::jsonb));
end;
$$;

create function atum.desktop_write_assistant_memory(
  target_user_id uuid, target_assistant_id uuid, expected_revision bigint,
  sync_enabled boolean, new_snapshot jsonb
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare current_revision bigint;
begin
  perform 1 from atum.assistants where id = target_assistant_id
    and owner_user_id = target_user_id and status = 'active' for update;
  if not found then raise exception 'assistant_not_found' using errcode = 'P0002'; end if;
  if expected_revision is null or expected_revision < 0 or sync_enabled is null
    or not atum_private.valid_assistant_memory(new_snapshot) then
    raise exception 'invalid_memory' using errcode = '22023'; end if;
  select revision into current_revision from atum_private.assistant_memory where assistant_id = target_assistant_id;
  if coalesce(current_revision,0) <> expected_revision then
    raise exception 'revision_conflict' using errcode = '40001'; end if;
  insert into atum_private.assistant_memory (assistant_id,revision,enabled,snapshot)
    values (target_assistant_id,expected_revision+1,sync_enabled,new_snapshot)
    on conflict (assistant_id) do update set revision=excluded.revision, enabled=excluded.enabled,
      snapshot=excluded.snapshot, updated_at=now();
  return atum.desktop_read_assistant_memory(target_user_id,target_assistant_id);
end;
$$;

revoke all on function atum.desktop_reserve_assistant_skill_bundle(uuid,uuid,text,integer) from public, anon, authenticated;
revoke all on function atum.desktop_read_assistant_skill_bundle(uuid,uuid,text) from public, anon, authenticated;
revoke all on function atum.desktop_read_assistant_memory(uuid,uuid) from public, anon, authenticated;
revoke all on function atum.desktop_write_assistant_memory(uuid,uuid,bigint,boolean,jsonb) from public, anon, authenticated;
grant execute on function atum.desktop_reserve_assistant_skill_bundle(uuid,uuid,text,integer) to service_role;
grant execute on function atum.desktop_read_assistant_skill_bundle(uuid,uuid,text) to service_role;
grant execute on function atum.desktop_read_assistant_memory(uuid,uuid) to service_role;
grant execute on function atum.desktop_write_assistant_memory(uuid,uuid,bigint,boolean,jsonb) to service_role;
-- No direct storage policies: only authenticated owner-checked API handlers may
-- use the service storage client. The bucket is never public.
