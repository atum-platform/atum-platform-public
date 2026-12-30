-- Account-owned portable desktop preferences. This is deliberately a narrow,
-- versioned document rather than a generic JSON storage API.
create table atum_private.account_preferences (
  account_id uuid primary key references auth.users(id) on delete cascade,
  revision bigint not null check (revision >= 1),
  snapshot jsonb not null,
  updated_at timestamptz not null default now()
);
alter table atum_private.account_preferences enable row level security;
revoke all on atum_private.account_preferences from public, anon, authenticated, service_role;

create function atum_private.valid_account_preferences_uuid_array(value jsonb, maximum integer)
returns boolean language plpgsql immutable set search_path = '' as $$
begin
  if value is null or jsonb_typeof(value) <> 'array' or jsonb_array_length(value) > maximum
    or exists (select 1 from jsonb_array_elements(value) element where jsonb_typeof(element) <> 'string'
      or element #>> '{}' !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')
    or (select count(*) from (select distinct element from jsonb_array_elements(value) element) distinct_values) <> jsonb_array_length(value) then
    return false;
  end if;
  return true;
end;
$$;

create function atum_private.valid_account_preferences_pet(value jsonb)
returns boolean language plpgsql immutable set search_path = '' as $$
declare kind text;
begin
  if value = 'null'::jsonb then return true; end if;
  if value is null or jsonb_typeof(value) <> 'object' or not value ? 'kind'
    or jsonb_typeof(value->'kind') <> 'string' then return false; end if;
  kind := value->>'kind';
  if kind = 'personal' then
    return value - array['kind','pet_id'] = '{}'::jsonb and value ?& array['kind','pet_id']
      and jsonb_typeof(value->'pet_id') = 'string'
      and value->>'pet_id' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$';
  end if;
  if kind in ('bundled','petdex') then
    return value - array['kind','slug'] = '{}'::jsonb and value ?& array['kind','slug']
      and jsonb_typeof(value->'slug') = 'string' and octet_length(value->>'slug') <= 96
      and value->>'slug' ~ '^[a-z0-9][a-z0-9._-]{0,79}$';
  end if;
  return kind = 'catalog' and value - array['kind','item_id'] = '{}'::jsonb and value ?& array['kind','item_id']
    and jsonb_typeof(value->'item_id') = 'string' and octet_length(value->>'item_id') <= 96
    and value->>'item_id' ~ '^[a-z0-9][a-z0-9._-]{0,79}$';
end;
$$;

create function atum_private.valid_account_preferences_app(value jsonb)
returns boolean language plpgsql immutable set search_path = '' as $$
declare kinds jsonb;
begin
  if value is null or jsonb_typeof(value) <> 'object'
    or value - array['language','appearance_mode','text_size_percent','notifications','completion_sound_variant','pet_roaming'] <> '{}'::jsonb then return false; end if;
  if value ? 'language' and (jsonb_typeof(value->'language') <> 'string' or value->>'language' not in ('vi','en')) then return false; end if;
  if value ? 'appearance_mode' and (jsonb_typeof(value->'appearance_mode') <> 'string' or value->>'appearance_mode' not in ('system','light','dark')) then return false; end if;
  if value ? 'text_size_percent' and (jsonb_typeof(value->'text_size_percent') <> 'number' or value->>'text_size_percent' !~ '^[0-9]+$' or (value->>'text_size_percent')::integer not between 19 and 516) then return false; end if;
  if value ? 'completion_sound_variant' and (jsonb_typeof(value->'completion_sound_variant') <> 'number' or value->>'completion_sound_variant' !~ '^[0-9]+$' or (value->>'completion_sound_variant')::integer not between 1 and 14) then return false; end if;
  if value ? 'pet_roaming' and jsonb_typeof(value->'pet_roaming') <> 'boolean' then return false; end if;
  if value ? 'notifications' then
    if jsonb_typeof(value->'notifications') <> 'object' or (value->'notifications') - array['enabled','kinds'] <> '{}'::jsonb
      or not ((value->'notifications') ?& array['enabled','kinds']) or jsonb_typeof(value->'notifications'->'enabled') <> 'boolean' then return false; end if;
    kinds := value->'notifications'->'kinds';
    if jsonb_typeof(kinds) <> 'object' or kinds - array['approval','input','turnDone','turnError','backgroundDone','credits'] <> '{}'::jsonb
      or not (kinds ?& array['approval','input','turnDone','turnError','backgroundDone','credits'])
      or exists (select 1 from jsonb_each(kinds) pair where jsonb_typeof(pair.value) <> 'boolean') then return false; end if;
  end if;
  return true;
end;
$$;

create function atum_private.valid_account_preferences(value jsonb)
returns boolean language plpgsql immutable set search_path = '' as $$
declare item record; setting jsonb;
begin
  if value is null or jsonb_typeof(value) <> 'object' or octet_length(value::text) > 32768
    or value - array['schema_version','app','roster','chat_pins','assistants'] <> '{}'::jsonb
    or not value ? 'schema_version' or value->'schema_version' <> '1'::jsonb then return false; end if;
  if value ? 'app' and not atum_private.valid_account_preferences_app(value->'app') then return false; end if;
  if value ? 'roster' then
    if jsonb_typeof(value->'roster') <> 'object' or (value->'roster') - array['pins','order'] <> '{}'::jsonb
      or not ((value->'roster') ?& array['pins','order'])
      or not atum_private.valid_account_preferences_uuid_array(value->'roster'->'pins',200)
      or not atum_private.valid_account_preferences_uuid_array(value->'roster'->'order',200) then return false; end if;
  end if;
  if value ? 'chat_pins' and not atum_private.valid_account_preferences_uuid_array(value->'chat_pins',5) then return false; end if;
  if value ? 'assistants' then
    if jsonb_typeof(value->'assistants') <> 'object' or (select count(*) from jsonb_object_keys(value->'assistants')) > 200 then return false; end if;
    for item in select assistant_entries.key, assistant_entries.value from jsonb_each(value->'assistants') assistant_entries loop
      setting := item.value;
      if item.key !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
        or jsonb_typeof(setting) <> 'object' or setting - array['pet'] <> '{}'::jsonb or not (setting ? 'pet')
        or jsonb_typeof(setting->'pet') <> 'object' or (setting->'pet') - array['ref','enabled','scale'] <> '{}'::jsonb
        or not ((setting->'pet') ?& array['ref','enabled','scale']) or not atum_private.valid_account_preferences_pet(setting->'pet'->'ref')
        or jsonb_typeof(setting->'pet'->'enabled') <> 'boolean' or jsonb_typeof(setting->'pet'->'scale') <> 'number'
        or (setting->'pet'->>'scale')::numeric < 0.1 or (setting->'pet'->>'scale')::numeric > 3 then return false; end if;
    end loop;
  end if;
  return true;
end;
$$;

alter table atum_private.account_preferences add constraint account_preferences_allowlist
  check (atum_private.valid_account_preferences(snapshot));

create function atum.desktop_read_account_preferences(target_account_id uuid)
returns jsonb language plpgsql security definer stable set search_path = '' as $$
declare current_preferences atum_private.account_preferences%rowtype;
begin
  select * into current_preferences from atum_private.account_preferences where account_id = target_account_id;
  return jsonb_build_object('account_id', target_account_id, 'revision', coalesce(current_preferences.revision,0),
    'snapshot', coalesce(current_preferences.snapshot, '{"schema_version":1}'::jsonb));
end;
$$;

create function atum.desktop_write_account_preferences(
  target_account_id uuid, expected_revision bigint, new_snapshot jsonb
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare current_preferences atum_private.account_preferences%rowtype; assistant_id text; conversation_id text;
begin
  if expected_revision is null or expected_revision < 0 or not atum_private.valid_account_preferences(new_snapshot) then
    raise exception 'invalid_preferences' using errcode = '22023'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(target_account_id::text, 124));
  if not exists (select 1 from auth.users where id = target_account_id) then raise exception 'account_not_found' using errcode = 'P0002'; end if;
  select * into current_preferences from atum_private.account_preferences where account_id = target_account_id for update;
  if coalesce(current_preferences.revision,0) <> expected_revision then raise exception 'revision_conflict' using errcode = 'PT409'; end if;
  if new_snapshot ? 'assistants' then
    for assistant_id in select key from jsonb_object_keys(new_snapshot->'assistants') key loop
      if not exists (select 1 from atum.assistants where id = assistant_id::uuid and owner_user_id = target_account_id
        and (status = 'active' or coalesce(current_preferences.snapshot->'assistants' ? assistant_id,false))) then
        raise exception 'assistant_not_found' using errcode = 'P0002'; end if;
    end loop;
  end if;
  if new_snapshot ? 'chat_pins' then
    for conversation_id in select jsonb_array_elements_text(new_snapshot->'chat_pins') loop
      -- A retained pin is only an opaque private preference; keeping it after
      -- leaving a room grants no access. New pins require current membership.
      if not coalesce(current_preferences.snapshot->'chat_pins' ? conversation_id,false)
        and not exists (select 1 from atum.conversations c where c.id = conversation_id::uuid
          and (c.user_id = target_account_id or exists (
            select 1 from atum.conversation_participants p where p.conversation_id=c.id
              and p.participant_type='user' and p.user_id=target_account_id and p.left_at is null))) then
        raise exception 'conversation_not_found' using errcode = 'P0002'; end if;
    end loop;
  end if;
  insert into atum_private.account_preferences(account_id,revision,snapshot)
    values (target_account_id,1,new_snapshot)
  on conflict (account_id) do update set revision = atum_private.account_preferences.revision + 1,
    snapshot = excluded.snapshot, updated_at = now()
  returning * into current_preferences;
  return jsonb_build_object('account_id',current_preferences.account_id,'revision',current_preferences.revision,'snapshot',current_preferences.snapshot);
end;
$$;

revoke all on function atum_private.valid_account_preferences_uuid_array(jsonb,integer) from public, anon, authenticated, service_role;
revoke all on function atum_private.valid_account_preferences_pet(jsonb) from public, anon, authenticated, service_role;
revoke all on function atum_private.valid_account_preferences_app(jsonb) from public, anon, authenticated, service_role;
revoke all on function atum_private.valid_account_preferences(jsonb) from public, anon, authenticated, service_role;
revoke all on function atum.desktop_read_account_preferences(uuid) from public, anon, authenticated;
revoke all on function atum.desktop_write_account_preferences(uuid,bigint,jsonb) from public, anon, authenticated;
grant execute on function atum.desktop_read_account_preferences(uuid) to service_role;
grant execute on function atum.desktop_write_account_preferences(uuid,bigint,jsonb) to service_role;
