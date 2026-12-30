-- Optional, URL-free presentation intent for an exact Turn resource.
--
-- The app may request that Atum present one emitted artifact. The host still
-- controls foreground matching, focus, navigation, and capability policy.
-- Existing five-field Phase 1 references remain valid.

create or replace function atum.persist_specialist_turn_reply(
  target_job_id uuid,
  target_lease_token uuid,
  target_reply_id uuid,
  reply_text text,
  introduction_offer jsonb default null,
  resource_refs jsonb default '[]'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  result jsonb;
  canonical_reply_id uuid;
begin
  if resource_refs is null or jsonb_typeof(resource_refs) <> 'array' then
    raise exception 'invalid_resource_refs' using errcode = '22023';
  end if;
  if jsonb_array_length(resource_refs) > 16 then
    raise exception 'too_many_resource_refs' using errcode = '22023';
  end if;
  if exists (
    select 1
    from jsonb_array_elements(resource_refs) reference
    where jsonb_typeof(reference.value) <> 'object'
  ) then
    raise exception 'invalid_resource_ref' using errcode = '22023';
  end if;
  if exists (
    select 1
    from jsonb_array_elements(resource_refs) reference
    where jsonb_typeof(reference.value -> 'kind') is distinct from 'string'
      or jsonb_typeof(reference.value -> 'resource_id') is distinct from 'string'
      or jsonb_typeof(reference.value -> 'type') is distinct from 'string'
      or jsonb_typeof(reference.value -> 'title') is distinct from 'string'
      or jsonb_typeof(reference.value -> 'status') is distinct from 'string'
      or reference.value ->> 'kind' <> 'artifact'
      or char_length(reference.value ->> 'resource_id') not between 1 and 200
      or char_length(reference.value ->> 'type') not between 1 and 100
      or char_length(reference.value ->> 'title') not between 1 and 500
      or reference.value ->> 'status' not in ('generating', 'ready')
      or (select count(*) from jsonb_object_keys(reference.value)) not between 5 and 6
      or exists (
        select 1 from jsonb_object_keys(reference.value) as object_key(name)
        where object_key.name not in ('kind', 'resource_id', 'type', 'title', 'status', 'presentation')
      )
      or (
        reference.value ? 'presentation'
        and (
          jsonb_typeof(reference.value -> 'presentation') is distinct from 'object'
          or jsonb_typeof(reference.value #> '{presentation,intent}') is distinct from 'string'
          or reference.value #>> '{presentation,intent}' <> 'open'
          or (select count(*) from jsonb_object_keys(reference.value -> 'presentation')) <> 1
          or exists (
            select 1
            from jsonb_object_keys(reference.value -> 'presentation') as presentation_key(name)
            where presentation_key.name <> 'intent'
          )
        )
      )
  ) then
    raise exception 'invalid_resource_ref' using errcode = '22023';
  end if;
  if (
    select count(*) <> count(distinct reference.value ->> 'resource_id')
    from jsonb_array_elements(resource_refs) reference
  ) then
    raise exception 'duplicate_resource_ref' using errcode = '22023';
  end if;

  result := atum.persist_specialist_turn_reply_v1(
    target_job_id,
    target_lease_token,
    target_reply_id,
    reply_text,
    introduction_offer
  );
  if result is null or result ->> 'state' <> 'completed' then
    return result;
  end if;

  canonical_reply_id := (result ->> 'reply_id')::uuid;
  update atum.messages message
  set metadata = jsonb_set(
    coalesce(message.metadata, '{}'::jsonb),
    '{resource_refs}',
    resource_refs,
    true
  )
  where message.id = canonical_reply_id
    and (
      not (coalesce(message.metadata, '{}'::jsonb) ? 'resource_refs')
      or message.metadata -> 'resource_refs' = resource_refs
    );
  if not found then
    raise exception 'specialist_resource_ref_conflict' using errcode = '23505';
  end if;

  return result;
end;
$$;

revoke all on function atum.persist_specialist_turn_reply(uuid, uuid, uuid, text, jsonb, jsonb)
  from public, anon, authenticated;
grant execute on function atum.persist_specialist_turn_reply(uuid, uuid, uuid, text, jsonb, jsonb)
  to service_role;
