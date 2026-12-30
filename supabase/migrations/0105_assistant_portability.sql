-- Owner-only portable definitions. Authority: spec/assistant-portability/v1.
-- Forward-only: legacy device counters never become server CAS clocks.
alter table atum.assistants
  add column identity_revision bigint not null default 1 check (identity_revision >= 1),
  add column definition_revision bigint not null default 0 check (definition_revision >= 0);

create table atum_private.assistant_definitions (
  assistant_id uuid primary key references atum.assistants(id) on delete cascade,
  definition jsonb not null,
  updated_at timestamptz not null default now()
);
alter table atum_private.assistant_definitions enable row level security;
revoke all on atum_private.assistant_definitions from public, anon, authenticated, service_role;

create function atum_private.assistant_identity_version()
returns trigger language plpgsql set search_path = '' as $$
begin
  if old.status = 'retired' and new.status <> 'retired' then
    raise exception 'assistant_retired' using errcode = '55000';
  end if;
  if (new.display_name, new.avatar, new.avatar_url, new.status, new.identity_id)
     is distinct from (old.display_name, old.avatar, old.avatar_url, old.status, old.identity_id) then
    new.identity_revision := old.identity_revision + 1;
  else
    new.identity_revision := old.identity_revision;
  end if;
  return new;
end;
$$;
revoke all on function atum_private.assistant_identity_version() from public, anon, authenticated, service_role;
create trigger assistant_identity_version before update on atum.assistants
  for each row execute function atum_private.assistant_identity_version();

create function atum_private.assistant_owner_projection(a atum.assistants)
returns jsonb language sql immutable set search_path = '' as $$
 select jsonb_build_object('id', a.id, 'identity_id', a.identity_id,
   'display_name', a.display_name, 'slug', a.slug, 'avatar', a.avatar,
   'avatar_url', a.avatar_url, 'is_default', a.is_default,
   'lifecycle_revision', a.lifecycle_revision, 'status', a.status,
   'identity_revision', a.identity_revision, 'definition_revision', a.definition_revision);
$$;
revoke all on function atum_private.assistant_owner_projection(atum.assistants) from public, anon, authenticated, service_role;

create or replace function atum.desktop_assistants_projection(target_user_id uuid)
returns jsonb language sql security definer stable set search_path = '' as $$
 select coalesce(jsonb_agg(atum_private.assistant_owner_projection(a)
   order by a.is_default desc, a.display_name), '[]'::jsonb)
 from atum.assistants a where a.owner_user_id = target_user_id;
$$;

create or replace function atum.desktop_register_assistant(
  target_user_id uuid,
  target_identity_id uuid,
  new_display_name text,
  new_avatar text,
  as_default boolean,
  new_lifecycle_revision integer
)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  requested_name text := btrim(new_display_name);
  requested_avatar text := coalesce(btrim(new_avatar), '');
  existing atum.assistants%rowtype;
  outcome text := 'registered';
begin
  if target_user_id is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;
  if target_identity_id is null then
    raise exception 'identity_required' using errcode = '22023';
  end if;
  if requested_name is null
    or char_length(requested_name) < 1
    or char_length(requested_name) > 40
    or requested_name ~ '[\x00-\x1F\x7F]'
    or lower(requested_name) in ('moon', 'ben', 'andy', 'taylor', 'admin')
    -- Only the default row may carry the product's own name.
    or (not as_default and lower(requested_name) = 'atum') then
    raise exception 'invalid' using errcode = '22023';
  end if;
  if new_lifecycle_revision is null or new_lifecycle_revision < 1 then
    raise exception 'invalid_revision' using errcode = '22023';
  end if;
  if not exists (select 1 from atum.handles where user_id = target_user_id) then
    raise exception 'identity_not_found' using errcode = 'P0002';
  end if;

  if as_default then
    select * into existing from atum.assistants
      where owner_user_id = target_user_id and is_default for update;
    if not found then
      insert into atum.assistants (owner_user_id, identity_id, display_name, avatar, is_default, lifecycle_revision)
        select target_user_id, target_identity_id,
          coalesce(nullif(btrim(h.assistant_name), ''), requested_name),
          requested_avatar, true, new_lifecycle_revision
        from atum.handles h where h.user_id = target_user_id
        returning * into existing;
    elsif existing.identity_id is null then
      -- Claim identity without letting a stale first-device snapshot erase
      -- shell renames or regress the hosted revision.
      update atum.assistants
        set identity_id = target_identity_id,
            display_name = case when new_lifecycle_revision > existing.lifecycle_revision
              then requested_name else existing.display_name end,
            avatar = case when new_lifecycle_revision > existing.lifecycle_revision
              then requested_avatar else existing.avatar end,
            lifecycle_revision = greatest(existing.lifecycle_revision, new_lifecycle_revision),
            updated_at = now()
        where id = existing.id returning * into existing;
    elsif existing.identity_id <> target_identity_id then
      -- Another machine already holds the default's identity: the caller adopts it.
      outcome := 'adopt';
    elsif existing.status = 'retired' or existing.definition_revision > 0 then
      outcome := 'stale';
    elsif new_lifecycle_revision > existing.lifecycle_revision then
      update atum.assistants
        set display_name = requested_name, avatar = requested_avatar,
            lifecycle_revision = new_lifecycle_revision, updated_at = now()
        where id = existing.id returning * into existing;
    else
      outcome := 'stale';
    end if;
  else
    select * into existing from atum.assistants
      where owner_user_id = target_user_id and identity_id = target_identity_id for update;
    if not found then
      insert into atum.assistants (owner_user_id, identity_id, display_name, avatar, is_default, lifecycle_revision)
        values (target_user_id, target_identity_id, requested_name, requested_avatar, false, new_lifecycle_revision)
        returning * into existing;
    elsif existing.is_default then
      -- The identity is the owner's default; a non-default registration of it is a client error.
      raise exception 'identity_is_default' using errcode = '22023';
    elsif existing.status = 'retired' or existing.definition_revision > 0 then
      outcome := 'stale';
    elsif new_lifecycle_revision > existing.lifecycle_revision then
      update atum.assistants
        set display_name = requested_name, avatar = requested_avatar, status = 'active',
            lifecycle_revision = new_lifecycle_revision, updated_at = now()
        where id = existing.id returning * into existing;
    else
      outcome := 'stale';
    end if;
  end if;

  return jsonb_build_object('outcome', outcome,
    'assistant', atum_private.assistant_owner_projection(existing));
end;
$$;

-- Validate at the database boundary as well as HTTP: service-only writers
-- cannot accidentally turn an arbitrary config blob into a sync payload.
create function atum_private.valid_assistant_definition(value jsonb)
returns boolean language plpgsql immutable set search_path = '' as $$
declare skill jsonb; skill_name text; names text[] := '{}';
begin
  if value is null or jsonb_typeof(value) <> 'object' then return false; end if;
  if value - array['schema_version','soul','model_alias','reasoning','skills'] <> '{}'::jsonb
    or not value ?& array['schema_version','soul','model_alias','reasoning','skills']
    or value->'schema_version' <> '1'::jsonb
    or jsonb_typeof(value->'soul') <> 'string'
    or octet_length(value->>'soul') > 65536
    or jsonb_typeof(value->'model_alias') <> 'string'
    or value->>'model_alias' not in ('binh-minh','nguyet-thuc','nhat-thuc')
    or jsonb_typeof(value->'skills') <> 'array' then return false; end if;
  if value->'reasoning' <> 'null'::jsonb then
    if jsonb_typeof(value->'reasoning') <> 'object' then return false; end if;
    if (value->'reasoning') - array['enabled','effort'] <> '{}'::jsonb
      or not (value->'reasoning') ?& array['enabled','effort']
      or jsonb_typeof(value->'reasoning'->'enabled') <> 'boolean'
      or not ((value->'reasoning'->'enabled' = 'false'::jsonb and value->'reasoning'->'effort' = 'null'::jsonb) or
        (value->'reasoning'->'enabled' = 'true'::jsonb and jsonb_typeof(value->'reasoning'->'effort') = 'string' and
         value->'reasoning'->>'effort' in ('minimal','low','medium','high','xhigh','max')))
      then return false; end if;
  end if;
  if jsonb_array_length(value->'skills') > 512 then return false; end if;
  for skill in select jsonb_array_elements(value->'skills') loop
    if jsonb_typeof(skill) <> 'object' then return false; end if;
    if skill - array['name','sha256'] <> '{}'::jsonb or not skill ?& array['name','sha256']
      or jsonb_typeof(skill->'name') <> 'string' or jsonb_typeof(skill->'sha256') <> 'string'
      or skill->>'sha256' !~ '^[0-9a-f]{64}$' then return false; end if;
    skill_name := skill->>'name';
    if char_length(skill_name) not between 1 and 200 or skill_name ~ '[\\\x00-\x1F\x7F]'
      or skill_name like '/%' or skill_name like '%/' or skill_name like '%//%'
      or string_to_array(skill_name, '/') && array['.','..'] or skill_name = any(names)
      then return false; end if;
    names := array_append(names, skill_name);
  end loop;
  return true;
end;
$$;
revoke all on function atum_private.valid_assistant_definition(jsonb) from public, anon, authenticated, service_role;
alter table atum_private.assistant_definitions add constraint assistant_definition_allowlist
  check (atum_private.valid_assistant_definition(definition));

create function atum.desktop_read_assistant_definition(target_user_id uuid, target_assistant_id uuid)
returns jsonb language plpgsql security definer stable set search_path = '' as $$
declare a atum.assistants%rowtype; body jsonb;
begin
  if target_user_id is null then raise exception 'authentication_required' using errcode = '42501'; end if;
  select * into a from atum.assistants where id = target_assistant_id and owner_user_id = target_user_id;
  if not found or a.status <> 'active' then raise exception 'assistant_not_found' using errcode = 'P0002'; end if;
  select definition into body from atum_private.assistant_definitions where assistant_id = a.id;
  if not found then raise exception 'definition_not_found' using errcode = 'P0002'; end if;
  return jsonb_build_object('assistant', atum_private.assistant_owner_projection(a),
    'definition', body, 'definition_revision', a.definition_revision, 'identity_revision', a.identity_revision);
end;
$$;

create function atum.desktop_write_assistant_definition(
  target_user_id uuid, target_assistant_id uuid, expected_definition_revision bigint,
  expected_identity_revision bigint, new_display_name text, new_avatar text, new_definition jsonb
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare a atum.assistants%rowtype; old_body jsonb;
begin
  if target_user_id is null then raise exception 'authentication_required' using errcode = '42501'; end if;
  if not atum_private.valid_assistant_definition(new_definition)
    or expected_definition_revision is null or expected_definition_revision < 0
    or expected_identity_revision is null or expected_identity_revision < 1
    or new_display_name is null or new_avatar is null
    then raise exception 'invalid_definition' using errcode = '22023'; end if;
  select * into a from atum.assistants where id = target_assistant_id and owner_user_id = target_user_id for update;
  if not found or a.status <> 'active' then raise exception 'assistant_not_found' using errcode = 'P0002'; end if;
  select definition into old_body from atum_private.assistant_definitions where assistant_id = a.id;
  if (a.definition_revision = expected_definition_revision or a.definition_revision = expected_definition_revision + 1)
    and (a.identity_revision = expected_identity_revision or a.identity_revision = expected_identity_revision + 1)
    and old_body = new_definition and a.display_name = btrim(new_display_name) and a.avatar = btrim(new_avatar) then
    return atum.desktop_read_assistant_definition(target_user_id, target_assistant_id);
  end if;
  if a.definition_revision <> expected_definition_revision or a.identity_revision <> expected_identity_revision then
    raise exception 'revision_conflict' using errcode = '40001';
  end if;
  update atum.assistants set display_name = btrim(new_display_name), avatar = btrim(new_avatar),
    definition_revision = definition_revision + 1, updated_at = now()
    where id = a.id;
  insert into atum_private.assistant_definitions(assistant_id, definition) values (a.id, new_definition)
    on conflict (assistant_id) do update set definition = excluded.definition, updated_at = now();
  return atum.desktop_read_assistant_definition(target_user_id, target_assistant_id);
end;
$$;

-- Old clients may still retire metadata-only agents. Once enrolled, they must
-- update to a client which carries the server precondition.
create or replace function atum.desktop_retire_assistant(
  target_user_id uuid, target_identity_id uuid, new_lifecycle_revision integer
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare a atum.assistants%rowtype;
begin
  if target_user_id is null then raise exception 'authentication_required' using errcode = '42501'; end if;
  select * into a from atum.assistants where owner_user_id = target_user_id and identity_id = target_identity_id for update;
  if not found then raise exception 'assistant_not_found' using errcode = 'P0002'; end if;
  if a.is_default then raise exception 'default_cannot_be_retired' using errcode = '22023'; end if;
  if a.definition_revision > 0 then raise exception 'revision_conflict' using errcode = '40001'; end if;
  if new_lifecycle_revision is null or new_lifecycle_revision <= a.lifecycle_revision then
    return jsonb_build_object('outcome','stale','status',a.status,'lifecycle_revision',a.lifecycle_revision);
  end if;
  update atum.assistants set status = 'retired', lifecycle_revision = new_lifecycle_revision, updated_at = now()
    where id = a.id returning * into a;
  return jsonb_build_object('outcome','retired','status',a.status,'lifecycle_revision',a.lifecycle_revision,
    'identity_revision',a.identity_revision);
end;
$$;

create function atum.desktop_retire_assistant_v2(target_user_id uuid, target_identity_id uuid, expected_identity_revision bigint)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare a atum.assistants%rowtype;
begin
  if target_user_id is null then raise exception 'authentication_required' using errcode = '42501'; end if;
  select * into a from atum.assistants where owner_user_id = target_user_id and identity_id = target_identity_id for update;
  if not found then raise exception 'assistant_not_found' using errcode = 'P0002'; end if;
  if a.is_default then raise exception 'default_cannot_be_retired' using errcode = '22023'; end if;
  if a.status <> 'retired' then
    if expected_identity_revision is null or expected_identity_revision <> a.identity_revision then
      raise exception 'revision_conflict' using errcode = '40001';
    end if;
    update atum.assistants set status = 'retired', updated_at = now() where id = a.id returning * into a;
  end if;
  return jsonb_build_object('outcome','retired','status',a.status,'lifecycle_revision',a.lifecycle_revision,
    'identity_revision',a.identity_revision, 'assistant',atum_private.assistant_owner_projection(a));
end;
$$;

revoke all on function atum.desktop_read_assistant_definition(uuid,uuid) from public, anon, authenticated, service_role;
revoke all on function atum.desktop_write_assistant_definition(uuid,uuid,bigint,bigint,text,text,jsonb) from public, anon, authenticated, service_role;
revoke all on function atum.desktop_retire_assistant_v2(uuid,uuid,bigint) from public, anon, authenticated, service_role;
grant execute on function atum.desktop_read_assistant_definition(uuid,uuid) to service_role;
grant execute on function atum.desktop_write_assistant_definition(uuid,uuid,bigint,bigint,text,text,jsonb) to service_role;
grant execute on function atum.desktop_retire_assistant_v2(uuid,uuid,bigint) to service_role;
