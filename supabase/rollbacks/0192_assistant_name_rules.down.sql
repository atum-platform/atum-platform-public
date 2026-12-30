-- Rollback of 0192_assistant_name_rules.sql.  Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0192_assistant_name_rules.down.sql
-- It restores the 0100 name constraints, 0141's atum.matrix_write_agent_definition, 0146's
-- atum.matrix_agent_create_begin and default-assistant trigger verbatim, and drops the name
-- functions. Names stored under 0192 are a subset of what 0100 accepts, so the restored
-- constraints hold. Matrix default assistants repaired from "Trợ lý" to "Atum" keep "Atum":
-- the repair is not reversible row by row, and Atum is what the desktop showed for them.
begin;

alter table atum.assistants drop constraint assistants_display_name_valid;
alter table atum.assistants add constraint assistants_display_name_valid check (
  char_length(btrim(display_name)) between 1 and 40
  and display_name !~ '[\x00-\x1F\x7F]'
  and lower(btrim(display_name)) not in ('moon', 'ben', 'andy', 'taylor', 'admin')
  and (is_default or lower(btrim(display_name)) <> 'atum')
);
alter table atum.handles drop constraint handles_assistant_name_valid;
alter table atum.handles add constraint handles_assistant_name_valid check (
  assistant_name is null or (
    char_length(trim(assistant_name)) between 1 and 40
    and assistant_name !~ '[\n\r\t]'
    and lower(trim(assistant_name)) not in ('moon', 'ben', 'andy', 'taylor', 'admin')
  )
);

create or replace function atum.matrix_write_agent_definition(p_owner uuid,p_assistant uuid,
  expected_definition_revision bigint,expected_identity_revision bigint,new_display_name text,new_avatar text,new_definition jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a atum.assistants; old_body jsonb;
begin
  a := atum_private.matrix_owned_assistant(p_owner,p_assistant);
  if not atum_private.valid_assistant_definition(new_definition)
    or expected_definition_revision is null or expected_definition_revision<0
    or expected_identity_revision is null or expected_identity_revision<1
    or new_display_name is null or new_avatar is null then raise exception 'matrix_invalid'; end if;
  -- No dangling reservation, another owner's bundle, or protected catalog source.
  if exists(select 1 from jsonb_array_elements(new_definition->'skills') s
    join atum_private.catalog_item_hashes h on h.sha256=s->>'sha256') then
    raise exception 'catalog_owned' using errcode='PT409'; end if;
  if exists(select 1 from jsonb_array_elements(new_definition->'skills') s where not exists
    (select 1 from atum_private.assistant_skill_bundles b where b.owner_principal=p_owner
      and b.sha256=s->>'sha256' and b.available)) then
    raise exception 'content_unavailable' using errcode='PT409'; end if;
  select definition into old_body from atum_private.assistant_definitions where assistant_id=a.id;
  if a.definition_revision in (expected_definition_revision,expected_definition_revision+1)
    and a.identity_revision in (expected_identity_revision,expected_identity_revision+1)
    and old_body=new_definition and a.display_name=btrim(new_display_name) and a.avatar=btrim(new_avatar) then
    return atum.matrix_read_agent_definition(p_owner,p_assistant);
  end if;
  if a.definition_revision<>expected_definition_revision or a.identity_revision<>expected_identity_revision then
    raise exception 'revision_conflict' using errcode='PT409'; end if;
  update atum.assistants set display_name=btrim(new_display_name),avatar=btrim(new_avatar),
    definition_revision=definition_revision+1,updated_at=now() where id=a.id;
  insert into atum_private.assistant_definitions(assistant_id,definition) values(a.id,new_definition)
    on conflict(assistant_id) do update set definition=excluded.definition,updated_at=now();
  return atum.matrix_read_agent_definition(p_owner,p_assistant);
end $$;

create or replace function atum.matrix_agent_create_begin(p_owner uuid, p_request uuid, p_name text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.matrix_agent_create_requests;
  v_name text := btrim(p_name);
begin
  -- The assistant name rule (0100) for a non-default assistant, checked before any MAS
  -- account exists for it.
  if p_request is null or v_name is null or char_length(v_name) not between 1 and 40
    or v_name ~ '[\x00-\x1F\x7F]' or lower(v_name) in ('moon', 'ben', 'andy', 'taylor', 'admin', 'atum')
  then
    raise exception 'matrix_invalid';
  end if;
  -- The advisory lock first, as in finish (and 0132, 0139), then row share locks.
  perform pg_advisory_xact_lock(hashtextextended('matrix-agent-create:' || p_owner::text, 146));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if (atum_private.matrix_local_agent(p_owner, null)).principal is null then raise exception 'matrix_denied'; end if;
  select * into r from atum_private.matrix_agent_create_requests where owner = p_owner and request = p_request;
  if found then
    if r.display_name <> v_name then raise exception 'matrix_conflict'; end if;
    if r.agent is not null then
      return jsonb_build_object('state', 'bound', 'agent', atum_private.matrix_agent_entry(p_owner, r.agent));
    end if;
    return jsonb_build_object('state', 'create', 'username', r.username, 'displayName', r.display_name);
  end if;
  if (select count(*) from atum_private.matrix_agent_create_requests where owner = p_owner) >= 50 then
    raise exception 'matrix_quota' using errcode = 'PT409';
  end if;
  insert into atum_private.matrix_agent_create_requests (owner, request, username, display_name)
    values (p_owner, p_request, 'agent-' || encode(extensions.gen_random_bytes(10), 'hex'), v_name)
    returning * into r;
  return jsonb_build_object('state', 'create', 'username', r.username, 'displayName', r.display_name);
end $$;

create or replace function atum_private.matrix_default_assistant() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if new.app_id is null and not exists (
    select 1 from atum.assistants where owner_principal = new.owner and is_default) then
    insert into atum.assistants (owner_principal, principal, identity_id, display_name, is_default)
      values (new.owner, new.principal, gen_random_uuid(), 'Trợ lý', true);
  end if;
  return new;
end $$;

drop function atum.assistant_name_check(text, boolean);
drop function atum_private.matrix_assistant_name_taken(uuid, uuid, text);
drop function atum_private.assistant_name_accept(text, boolean);
drop function atum_private.assistant_name_normalize(text);
drop function atum_private.assistant_name_reserved(text, boolean);
drop function atum_private.fold_name(text);
drop function atum_private.assistant_name_skeleton(text);
drop function atum_private.assistant_name_key(text);
drop function atum_private.assistant_name_shape_ok(text);
drop function atum_private.assistant_name_emoji();
drop function atum_private.assistant_name_latin();

revoke all on function atum.matrix_write_agent_definition(uuid,uuid,bigint,bigint,text,text,jsonb),
  atum.matrix_agent_create_begin(uuid,uuid,text) from public, anon, authenticated;
grant execute on function atum.matrix_write_agent_definition(uuid,uuid,bigint,bigint,text,text,jsonb),
  atum.matrix_agent_create_begin(uuid,uuid,text) to service_role;
commit;
