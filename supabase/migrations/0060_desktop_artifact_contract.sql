-- Desktop Action Panel contract: project only bounded, URL-free resource
-- references and resolve one reference under server-derived conversation/app
-- authority. The authenticated desktop never supplies an app slug or user id.

create function atum.desktop_resource_refs_json(source jsonb)
returns jsonb
language plpgsql
immutable
set search_path = ''
as $$
declare
  reference jsonb;
  result jsonb := '[]'::jsonb;
  seen_ids text[] := array[]::text[];
  resource_id text;
begin
  if pg_catalog.jsonb_typeof(source) <> 'array'
    or pg_catalog.jsonb_array_length(source) > 16 then
    return null;
  end if;
  if pg_catalog.jsonb_array_length(source) = 0 then return '[]'::jsonb; end if;

  for reference in select value from pg_catalog.jsonb_array_elements(source)
  loop
    resource_id := reference ->> 'resource_id';
    if pg_catalog.jsonb_typeof(reference) <> 'object'
      or (select pg_catalog.count(*) from pg_catalog.jsonb_object_keys(reference)) not between 5 and 6
      or exists (
        select 1 from pg_catalog.jsonb_object_keys(reference) key
        where key not in ('kind', 'resource_id', 'type', 'title', 'status', 'presentation')
      )
      or pg_catalog.jsonb_typeof(reference -> 'kind') is distinct from 'string'
      or pg_catalog.jsonb_typeof(reference -> 'resource_id') is distinct from 'string'
      or pg_catalog.jsonb_typeof(reference -> 'status') is distinct from 'string'
      or reference ->> 'kind' <> 'artifact'
      or resource_id !~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,199}$'
      or pg_catalog.jsonb_typeof(reference -> 'type') is distinct from 'string'
      or pg_catalog.char_length(reference ->> 'type') not between 1 and 100
      or pg_catalog.jsonb_typeof(reference -> 'title') is distinct from 'string'
      or pg_catalog.char_length(reference ->> 'title') not between 1 and 500
      or reference ->> 'status' not in ('generating', 'ready')
      or resource_id = any(seen_ids)
      or (
        reference ? 'presentation' and (
          reference -> 'presentation' <> '{"intent":"open"}'::jsonb
        )
      ) then
      return null;
    end if;
    seen_ids := pg_catalog.array_append(seen_ids, resource_id);
    result := result || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'kind', 'artifact',
        'resource_id', resource_id,
        'type', reference ->> 'type',
        'title', reference ->> 'title',
        'status', reference ->> 'status'
      ) || case when reference ? 'presentation'
        then pg_catalog.jsonb_build_object('presentation', '{"intent":"open"}'::jsonb)
        else '{}'::jsonb end
    );
  end loop;
  return result;
end;
$$;

comment on function atum.desktop_resource_refs_json(jsonb) is
  'Fail-closed desktop projection of bounded URL-free atum.artifact v0 references.';
revoke all on function atum.desktop_resource_refs_json(jsonb) from public, anon, authenticated;
grant execute on function atum.desktop_resource_refs_json(jsonb) to service_role;

-- Audit rows accepted by the older artifact-v0 shape. They remain deliberately
-- unprojected until a writer replaces resource_refs with the URL-free shape;
-- unrelated metadata updates must continue to work during that compatibility
-- window. The warning provides deploy evidence without deleting user data.
do $$
declare
  invalid_legacy_rows bigint;
begin
  select pg_catalog.count(*) into invalid_legacy_rows
  from atum.messages message
  where message.metadata ? 'resource_refs'
    and atum.desktop_resource_refs_json(message.metadata -> 'resource_refs') is null;
  if invalid_legacy_rows > 0 then
    raise warning 'desktop artifact contract: % legacy message rows remain unprojected until resource_refs are replaced',
      invalid_legacy_rows;
  end if;
end;
$$;

create function atum.require_url_free_resource_refs()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.metadata ? 'resource_refs' then
    if tg_op = 'INSERT' then
      if atum.desktop_resource_refs_json(new.metadata -> 'resource_refs') is null then
        raise exception 'invalid_resource_refs' using errcode = '22023';
      end if;
    elsif new.metadata -> 'resource_refs' is distinct from old.metadata -> 'resource_refs'
      and atum.desktop_resource_refs_json(new.metadata -> 'resource_refs') is null then
      raise exception 'invalid_resource_refs' using errcode = '22023';
    end if;
  end if;
  return new;
end;
$$;

create trigger messages_require_url_free_resource_refs
before insert or update of metadata on atum.messages
for each row execute function atum.require_url_free_resource_refs();

revoke all on function atum.require_url_free_resource_refs() from public, anon, authenticated;

create or replace function atum.desktop_message_metadata_json(source jsonb)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select nullif(
    case when pg_catalog.jsonb_typeof(source -> 'specialist_dispatch') = 'object' then
      pg_catalog.jsonb_build_object('specialist_dispatch', (
        select coalesce(pg_catalog.jsonb_object_agg(entry.key, entry.value), '{}'::jsonb)
        from pg_catalog.jsonb_each(source -> 'specialist_dispatch') entry
        where entry.key in ('state', 'specialist', 'error_code')
      )) else '{}'::jsonb end
    || case when pg_catalog.jsonb_typeof(source -> 'andy_memory') = 'object' then
      pg_catalog.jsonb_build_object('andy_memory', (
        select coalesce(pg_catalog.jsonb_object_agg(entry.key, entry.value), '{}'::jsonb)
        from pg_catalog.jsonb_each(source -> 'andy_memory') entry
        where entry.key in ('v', 'outcome', 'used')
      )) else '{}'::jsonb end
    || case when pg_catalog.jsonb_typeof(source -> 'agent_session') = 'object' then
      pg_catalog.jsonb_build_object('agent_session', (
        select coalesce(pg_catalog.jsonb_object_agg(entry.key, entry.value), '{}'::jsonb)
        from pg_catalog.jsonb_each(source -> 'agent_session') entry
        where entry.key in ('session_id', 'request_id', 'state')
      )) else '{}'::jsonb end
    || case when pg_catalog.jsonb_array_length(
      coalesce(atum.desktop_resource_refs_json(source -> 'resource_refs'), '[]'::jsonb)
    ) > 0 then
      pg_catalog.jsonb_build_object('resource_refs', atum.desktop_resource_refs_json(source -> 'resource_refs'))
      else '{}'::jsonb end,
    '{}'::jsonb
  );
$$;

comment on function atum.desktop_message_metadata_json(jsonb) is
  'Server-owned desktop metadata allowlist, including bounded URL-free artifact references.';
revoke all on function atum.desktop_message_metadata_json(jsonb) from public, anon, authenticated;
grant execute on function atum.desktop_message_metadata_json(jsonb) to service_role;

create function atum.resolve_desktop_artifact_ref(
  target_user_id uuid,
  target_conversation_id uuid,
  target_resource_id text,
  target_revision text default null
)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  with authorized_specialist as (
    select pg_catalog.min(participant.specialist) as specialist
    from atum.conversation_participants participant
    where participant.conversation_id = target_conversation_id
      and (
        (participant.participant_type = 'user' and participant.user_id = target_user_id)
        or participant.participant_type = 'specialist'
      )
    having pg_catalog.count(*) filter (
      where participant.participant_type = 'user' and participant.user_id = target_user_id
    ) = 1
      and pg_catalog.count(*) filter (where participant.participant_type = 'specialist') = 1
  ), matched as (
    select authority.specialist, reference.value as resource_ref
    from authorized_specialist authority
    join atum.messages message
      on message.conversation_id = target_conversation_id
      and message.sender_type = 'specialist'
      and message.sender_id = authority.specialist
    cross join lateral pg_catalog.jsonb_array_elements(
      coalesce(atum.desktop_resource_refs_json(message.metadata -> 'resource_refs'), '[]'::jsonb)
    ) reference(value)
    where target_revision is null
      and reference.value ->> 'resource_id' = target_resource_id
    order by message.created_at desc, message.id desc
    limit 1
  )
  select pg_catalog.jsonb_build_object(
    'specialist', matched.specialist,
    'resource_ref', matched.resource_ref
  )
  from matched;
$$;

comment on function atum.resolve_desktop_artifact_ref(uuid,uuid,text,text) is
  'Resolves one URL-free artifact reference only inside the authenticated user conversation; app authority is server-derived.';
revoke all on function atum.resolve_desktop_artifact_ref(uuid,uuid,text,text)
  from public, anon, authenticated;
grant execute on function atum.resolve_desktop_artifact_ref(uuid,uuid,text,text) to service_role;
