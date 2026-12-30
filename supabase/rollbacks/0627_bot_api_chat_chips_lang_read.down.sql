-- Rollback for 0627_bot_api_chat_chips_lang_read.sql: restores the 4-argument
-- `atum.matrix_app_bot_chat_chips_read` body from 0622_bot_api_chat_chips.sql
-- (grants are kept by `create or replace`) and drops the 5-argument overload.
-- Roll the Shell back to a pre-0627 build first: the 1.5 Shell calls the
-- 5-argument read. After this rollback, rows that store `lang` again fail the
-- pre-1.5 strict read until they are rewritten or expire.

begin;

create or replace function atum.matrix_app_bot_chat_chips_read(
  p_principal uuid,
  p_app uuid,
  p_expected_app_version_id uuid,
  p_room_ref text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.bot_api_apps;
  row_chips atum_private.bot_api_chat_chips;
  v_person_ref text;
  v_chat_id bigint;
  v_canonical_room text;
  v_binding_rev bigint := 0;
  now_ms bigint := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
  filtered jsonb := '[]'::jsonb;
begin
  perform atum_private.require_app_owner(null::uuid, p_principal);
  if p_expected_app_version_id is null
    or p_room_ref is null or octet_length(p_room_ref) not between 1 and 255 or left(p_room_ref, 1) <> '!' then
    raise exception 'bot_api_invalid' using errcode = '22023';
  end if;

  select * into a from atum_private.bot_api_apps ba where ba.app_id = p_app;
  if not found or a.transport_mode <> 'bot_api' or a.access_revoked_at is not null then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'cleared', false, 'chips', '[]'::jsonb);
  end if;

  if not exists (
    select 1
    from atum.apps app
    join atum.app_versions ver on ver.id = app.active_version_id and ver.app_id = app.id
    where app.id = p_app
      and app.status = 'active'
      and app.active_version_id = p_expected_app_version_id
      and ver.status = 'approved'
      and ver.conformance_status = 'passed'
  ) then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'cleared', false, 'chips', '[]'::jsonb);
  end if;

  select cr.room_id into v_canonical_room
  from atum_private.canonical_rooms cr
  where cr.owner = p_principal and cr.app_id = p_app;
  if v_canonical_room is distinct from p_room_ref then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'cleared', false, 'chips', '[]'::jsonb);
  end if;

  v_person_ref := atum_private.bot_api_person_ref(p_principal);
  if v_person_ref is null then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'cleared', false, 'chips', '[]'::jsonb);
  end if;

  select pw.numeric_id into v_chat_id
  from atum_private.bot_api_pairwise_ids pw
  where pw.app_id = p_app and pw.kind = 'person' and pw.principal_ref = v_person_ref;
  if v_chat_id is null then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'cleared', false, 'chips', '[]'::jsonb);
  end if;

  select coalesce(b.revision, 0) into v_binding_rev
  from atum_private.bot_panel_bindings b
  where b.app_id = p_app and b.principal = p_principal;
  if not found then
    v_binding_rev := 0;
  end if;

  select * into row_chips
  from atum_private.bot_api_chat_chips c
  where c.app_id = p_app and c.chat_id = v_chat_id;

  if not found
    or row_chips.invalidated
    or row_chips.access_epoch <> a.access_epoch
    or row_chips.app_version_id <> p_expected_app_version_id
    or row_chips.binding_revision <> v_binding_rev
    or row_chips.room_ref <> p_room_ref then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'cleared', false, 'chips', '[]'::jsonb);
  end if;

  select coalesce(jsonb_agg(c.val order by c.ord), '[]'::jsonb) into filtered
  from jsonb_array_elements(row_chips.chips) with ordinality as c(val, ord)
  where (c.val ->> 'expires_at') ~ '^[0-9]+$'
    and (c.val ->> 'expires_at')::bigint > now_ms
    and not exists (
      select 1 from atum_private.bot_api_chat_chip_dismissals d
      where d.app_id = p_app and d.chat_id = v_chat_id and d.instance_id = (c.val ->> 'instance_id')
    );

  return jsonb_build_object(
    'profile', 'atum.chat-chips/1',
    'revision', row_chips.revision,
    'cleared', row_chips.cleared,
    'chips', filtered
  );
end $$;

drop function if exists atum.matrix_app_bot_chat_chips_read(uuid, uuid, uuid, text, boolean);

commit;
