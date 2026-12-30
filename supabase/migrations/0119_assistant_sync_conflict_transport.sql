-- Stale application revisions cannot succeed on transaction retry. PostgREST 14
-- retries 40001 indefinitely; use its explicit HTTP conflict SQLSTATE instead.
-- Preserve existing function bodies, ownership checks, locks, and ACLs.

create or replace function atum.desktop_write_assistant_definition(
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
    raise exception 'revision_conflict' using errcode = 'PT409';
  end if;
  update atum.assistants set display_name = btrim(new_display_name), avatar = btrim(new_avatar),
    definition_revision = definition_revision + 1, updated_at = now()
    where id = a.id;
  insert into atum_private.assistant_definitions(assistant_id, definition) values (a.id, new_definition)
    on conflict (assistant_id) do update set definition = excluded.definition, updated_at = now();
  return atum.desktop_read_assistant_definition(target_user_id, target_assistant_id);
end;
$$;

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
  if a.definition_revision > 0 then raise exception 'revision_conflict' using errcode = 'PT409'; end if;
  if new_lifecycle_revision is null or new_lifecycle_revision <= a.lifecycle_revision then
    return jsonb_build_object('outcome','stale','status',a.status,'lifecycle_revision',a.lifecycle_revision);
  end if;
  update atum.assistants set status = 'retired', lifecycle_revision = new_lifecycle_revision, updated_at = now()
    where id = a.id returning * into a;
  return jsonb_build_object('outcome','retired','status',a.status,'lifecycle_revision',a.lifecycle_revision,
    'identity_revision',a.identity_revision);
end;
$$;

create or replace function atum.desktop_retire_assistant_v2(target_user_id uuid, target_identity_id uuid, expected_identity_revision bigint)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare a atum.assistants%rowtype;
begin
  if target_user_id is null then raise exception 'authentication_required' using errcode = '42501'; end if;
  select * into a from atum.assistants where owner_user_id = target_user_id and identity_id = target_identity_id for update;
  if not found then raise exception 'assistant_not_found' using errcode = 'P0002'; end if;
  if a.is_default then raise exception 'default_cannot_be_retired' using errcode = '22023'; end if;
  if a.status <> 'retired' then
    if expected_identity_revision is null or expected_identity_revision <> a.identity_revision then
      raise exception 'revision_conflict' using errcode = 'PT409';
    end if;
    update atum.assistants set status = 'retired', updated_at = now() where id = a.id returning * into a;
  end if;
  return jsonb_build_object('outcome','retired','status',a.status,'lifecycle_revision',a.lifecycle_revision,
    'identity_revision',a.identity_revision, 'assistant',atum_private.assistant_owner_projection(a));
end;
$$;

create or replace function atum.desktop_write_assistant_memory(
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
    raise exception 'revision_conflict' using errcode = 'PT409'; end if;
  insert into atum_private.assistant_memory (assistant_id,revision,enabled,snapshot)
    values (target_assistant_id,expected_revision+1,sync_enabled,new_snapshot)
    on conflict (assistant_id) do update set revision=excluded.revision, enabled=excluded.enabled,
      snapshot=excluded.snapshot, updated_at=now();
  return atum.desktop_read_assistant_memory(target_user_id,target_assistant_id);
end;
$$;
