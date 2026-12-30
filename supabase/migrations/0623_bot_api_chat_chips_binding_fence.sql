-- 0623_bot_api_chat_chips_binding_fence.sql
-- Additive binding-revision precondition (`p_expected_binding_revision`) on
-- `atum.bot_api_chat_chips_set` so a stale publisher carrying `expected_revision=0`
-- after an unlink+relink invalidation cannot land prior-owner chips under the
-- replacement binding epoch.

drop function if exists atum.bot_api_chat_chips_set(uuid, uuid, bigint, jsonb, text, bigint, timestamptz);

create function atum.bot_api_chat_chips_set(
  p_app uuid,
  p_expected_app_version_id uuid,
  p_chat_id bigint,
  p_chips jsonb,
  p_content_sha256 text,
  p_expected_revision bigint default null,
  p_expires_at timestamptz default null,
  p_expected_binding_revision bigint default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.bot_api_apps;
  existing atum_private.bot_api_chat_chips;
  v_person_ref text;
  v_principal uuid;
  v_binding_rev bigint := 0;
  v_canonical_room text;
  v_room text;
  v_binding_matches boolean := false;
  v_exposed_rev bigint := 0;
  v_stored_rev bigint := 0;
  new_rev bigint;
  is_cleared boolean;
  stamped jsonb := '[]'::jsonb;
  elem jsonb;
  inst_id text;
  i integer;
  now_at timestamptz := clock_timestamp();
begin
  a := atum_private.bot_api_app(p_app);
  if a.transport_mode <> 'bot_api' or a.access_revoked_at is not null then
    raise exception 'bot_api_access_revoked' using errcode = '42501';
  end if;
  if p_expected_app_version_id is null
    or p_chat_id is null or p_chat_id <= 0 or p_chat_id > 4503599627370495
    or p_chips is null or jsonb_typeof(p_chips) <> 'array' or jsonb_array_length(p_chips) > 4
    or p_content_sha256 is null or p_content_sha256 !~ '^[a-f0-9]{64}$'
    or (p_expected_revision is not null and (p_expected_revision < 0 or p_expected_revision > 9007199254740991))
    or (p_expected_binding_revision is not null and (p_expected_binding_revision < 0 or p_expected_binding_revision > 9007199254740991)) then
    raise exception 'bot_api_invalid' using errcode = '22023';
  end if;

  -- Fence SQL commit to the exact approved, active app version.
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
    raise exception 'bot_api_access_revoked' using errcode = '42501';
  end if;

  select pw.principal_ref into v_person_ref
  from atum_private.bot_api_pairwise_ids pw
  where pw.app_id = p_app and pw.kind = 'person' and pw.numeric_id = p_chat_id;
  if v_person_ref is null then
    raise exception 'bot_api_not_found' using errcode = '22023';
  end if;

  select u.principal into v_principal
  from atum_private.human_matrix_users u
  join atum.principal_identities pi
    on pi.principal = u.principal and pi.issuer = u.issuer and pi.subject = u.mas_user
  where u.matrix_user = v_person_ref
  limit 1;

  if v_principal is not null then
    select coalesce(b.revision, 0) into v_binding_rev
    from atum_private.bot_panel_bindings b
    where b.app_id = p_app and b.principal = v_principal
    for share;
    if not found then
      v_binding_rev := 0;
    end if;

    select cr.room_id into v_canonical_room
    from atum_private.canonical_rooms cr
    where cr.owner = v_principal and cr.app_id = p_app;
  end if;

  if v_canonical_room is not null then
    v_room := v_canonical_room;
  else
    select adm.admitted_room_ref into v_room
    from atum_private.bot_api_admissions adm
    where adm.app_id = p_app and adm.chat_id = p_chat_id and adm.mode = 'bot_api'
      and adm.source_kind in ('message', 'start')
    order by adm.admitted_at desc
    limit 1;
  end if;
  if v_room is null then
    raise exception 'bot_api_not_found' using errcode = '22023';
  end if;

  select * into existing
  from atum_private.bot_api_chat_chips c
  where c.app_id = p_app and c.chat_id = p_chat_id
  for update;

  if found then
    v_stored_rev := existing.revision;
    v_binding_matches := (
      not existing.invalidated
      and existing.access_epoch = a.access_epoch
      and existing.app_version_id = p_expected_app_version_id
      and existing.binding_revision = v_binding_rev
      and existing.room_ref = v_room
    );
    v_exposed_rev := case when v_binding_matches then existing.revision else 0 end;
  end if;

  -- Enforce binding-revision precondition before chip-revision CAS so an initial
  -- write carrying expected_revision=0 cannot land across an unlink+relink.
  if p_expected_binding_revision is not null and v_binding_rev <> p_expected_binding_revision then
    return jsonb_build_object(
      'conflict', true,
      'conflict_reason', 'binding_revision_mismatch',
      'revision', v_exposed_rev,
      'binding_revision', v_binding_rev,
      'unchanged', false
    );
  end if;

  is_cleared := jsonb_array_length(p_chips) = 0;

  if p_expected_revision is not null and v_exposed_rev <> p_expected_revision then
    -- Idempotent recovery for a lost publish response: if Shell committed the
    -- exact same payload on the immediately following revision (same binding,
    -- same cleared flag, identical content_sha256 — note that dismissals always
    -- overwrite content_sha256 with a distinct dismissal digest), confirm the
    -- already-committed revision without bumping or restoring any dismissed chip.
    if found
      and v_binding_matches
      and v_exposed_rev = p_expected_revision + 1
      and existing.cleared = is_cleared
      and existing.content_sha256 = p_content_sha256
      and (existing.expires_at is null or existing.expires_at > now_at) then
      return jsonb_build_object(
        'conflict', false,
        'revision', existing.revision,
        'binding_revision', v_binding_rev,
        'unchanged', true
      );
    end if;
    return jsonb_build_object(
      'conflict', true,
      'conflict_reason', 'revision_mismatch',
      'revision', v_exposed_rev,
      'binding_revision', v_binding_rev,
      'unchanged', false
    );
  end if;

  if found
    and v_binding_matches
    and existing.cleared = is_cleared
    and existing.content_sha256 = p_content_sha256
    and (existing.expires_at is null or existing.expires_at > now_at) then
    return jsonb_build_object(
      'conflict', false,
      'revision', existing.revision,
      'binding_revision', v_binding_rev,
      'unchanged', true
    );
  end if;

  if v_stored_rev >= 9007199254740991 then
    raise exception 'bot_api_id_exhausted' using errcode = '22023';
  end if;
  new_rev := v_stored_rev + 1;

  for i in 0..jsonb_array_length(p_chips) - 1 loop
    elem := p_chips -> i;
    if jsonb_typeof(elem) <> 'object' then
      raise exception 'bot_api_invalid' using errcode = '22023';
    end if;
    inst_id := 'chip_' || atum_private.bot_api_random_text(18);
    stamped := stamped || jsonb_build_array(elem || jsonb_build_object('instance_id', inst_id));
  end loop;

  insert into atum_private.bot_api_chat_chips(
    app_id, chat_id, app_version_id, access_epoch, binding_revision, room_ref,
    revision, invalidated, cleared, chips, content_sha256, expires_at, updated_at
  )
  values (
    p_app, p_chat_id, p_expected_app_version_id, a.access_epoch, v_binding_rev, v_room,
    new_rev, false, is_cleared, stamped, p_content_sha256,
    case when is_cleared then null else p_expires_at end, now_at
  )
  on conflict (app_id, chat_id) do update
  set app_version_id = excluded.app_version_id,
      access_epoch = excluded.access_epoch,
      binding_revision = excluded.binding_revision,
      room_ref = excluded.room_ref,
      revision = excluded.revision,
      invalidated = false,
      cleared = excluded.cleared,
      chips = excluded.chips,
      content_sha256 = excluded.content_sha256,
      expires_at = excluded.expires_at,
      updated_at = excluded.updated_at;

  return jsonb_build_object(
    'conflict', false,
    'revision', new_rev,
    'binding_revision', v_binding_rev,
    'unchanged', false
  );
end $$;

revoke all on function atum.bot_api_chat_chips_set(uuid, uuid, bigint, jsonb, text, bigint, timestamptz, bigint)
  from public, anon, authenticated;
grant execute on function atum.bot_api_chat_chips_set(uuid, uuid, bigint, jsonb, text, bigint, timestamptz, bigint)
  to service_role;
