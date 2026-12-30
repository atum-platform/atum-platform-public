-- Platform 10x Hot-Path Speedup Batch 5D (0680):
-- Additive single-transaction Postgres RPCs collapsing serial multi-RPC waterfalls on:
--   1. GET    /api/matrix/v1/apps                                -> atum.matrix_app_connection_states_batch(...)  (N -> 1 RPC)
--   2. /api/matrix/v1/contacts{,/{contactId}}                    -> atum.matrix_contacts_admitted(...)            (2 -> 1 RPC)
--   3. /api/matrix/v1/companies/{id}/people-roles & description  -> atum.company_people_roles_admitted(...)       (2 -> 1 RPC)
--   4. /api/matrix/v1/companies/{id}/bots{,/...} & leads         -> atum.company_bot_fleet_admitted(...)          (2 -> 1 RPC)
--   5. POST   /api/matrix/v1/companies/{id}/board/wave-a         -> atum.company_board_wave_a_admitted(...)       (2 -> 1 RPC)
--   6. GET/DELETE /api/matrix/v1/companies/{id}/base-mac         -> atum.company_base_mac_admitted(...)           (2 -> 1 RPC)
--   7. GET    /api/matrix/v1/chat-memory (list)                  -> atum.chat_memory_list_admitted(...)           (2 -> 1 RPC)
--
-- Zero-downtime additive migration: never drops, renames, or alters any existing RPC or table.
-- Standing rule 1 (client-trust invariant): every new RPC is SECURITY DEFINER with pinned
-- search_path = pg_catalog, pg_temp and EXECUTE granted exclusively to service_role; server-owned
-- principal/ownership columns are derived exclusively inside SQL from MAS (issuer, subject) or
-- service-supplied principal UUIDs and never client-settable.
-- Rate-limit durability: none of these wrappers perform separate rate-limit checks ahead of
-- throwing downstream calls; underlying domain RPCs (including contact_* rate-limit checks) keep
-- their exact existing transaction and error semantics.
begin;
set local lock_timeout = '5s';

-- ── 0. Guards ────────────────────────────────────────────────────────────────────────────────
do $guard$
begin
  if to_regprocedure('atum.matrix_resolve_principal(text,text)') is null
    or to_regprocedure('atum_private.app_connection_state_owned(uuid,uuid,uuid)') is null
    or to_regprocedure('atum.contact_list(uuid)') is null
    or to_regprocedure('atum.contact_read(uuid,uuid)') is null
    or to_regprocedure('atum.contact_save(uuid,bigint,text,text,text,text,text)') is null
    or to_regprocedure('atum.contact_update(uuid,uuid,bigint,jsonb,text)') is null
    or to_regprocedure('atum.contact_remove(uuid,uuid,bigint)') is null
    or to_regprocedure('atum.company_people_roles_read(uuid,uuid)') is null
    or to_regprocedure('atum.company_member_description_write(uuid,uuid,text,bigint,jsonb)') is null
    or to_regprocedure('atum.company_bot_list(uuid,uuid)') is null
    or to_regprocedure('atum.company_bot_create(uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_bot_ensure_default_cos(uuid,uuid)') is null
    or to_regprocedure('atum.company_bot_update(uuid,uuid,uuid,bigint,jsonb)') is null
    or to_regprocedure('atum.company_bot_retire(uuid,uuid,uuid,bigint)') is null
    or to_regprocedure('atum.company_bot_channel_admit(uuid,uuid,uuid,uuid,bigint)') is null
    or to_regprocedure('atum.company_bot_channel_revoke(uuid,uuid,uuid,uuid,bigint)') is null
    or to_regprocedure('atum.company_channel_lead_set(uuid,uuid,uuid,uuid,bigint)') is null
    or to_regprocedure('atum.company_channel_lead_remove(uuid,uuid,uuid,uuid,bigint)') is null
    or to_regprocedure('atum.company_board_wave_a_read(uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_board_wave_a_card(uuid,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_board_wave_a_views(uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_board_wave_a_approval(uuid,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_board_wave_a_dispatch(uuid,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_base_mac_status(uuid,uuid,integer)') is null
    or to_regprocedure('atum.company_base_mac_clear(uuid,uuid,bigint)') is null
    or to_regprocedure('atum.chat_memory_list(uuid)') is null then
    raise exception '0680 requires 0132, 0136, 0613, 0614, 0635, 0636, 0642, 0648 and 0676';
  end if;
end $guard$;

-- ── 1. Batched Matrix app connection state read (N -> 1 RPC) ─────────────────────────────────

create or replace function atum.matrix_app_connection_states_batch(
  target_principal uuid,
  target_app_ids uuid[]
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_ids uuid[];
  v_app_id uuid;
  v_out jsonb := '{}'::jsonb;
begin
  if target_principal is null or target_app_ids is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  select pg_catalog.array_agg(distinct id order by id)
    into v_ids
  from pg_catalog.unnest(target_app_ids) as u(id)
  where id is not null;

  if v_ids is null then
    return '{}'::jsonb;
  end if;
  if pg_catalog.array_length(v_ids, 1) > 100 then
    raise exception 'matrix_invalid' using errcode = '22023', detail = 'too_many_apps';
  end if;

  foreach v_app_id in array v_ids loop
    v_out := v_out || pg_catalog.jsonb_build_object(
      v_app_id::text,
      atum_private.app_connection_state_owned(null::uuid, target_principal, v_app_id)
    );
  end loop;

  return v_out;
end $$;

-- ── 2. Personal contacts single-RPC wrapper (2 -> 1 RPC) ─────────────────────────────────────

create or replace function atum.matrix_contacts_admitted(
  p_issuer text,
  p_subject text,
  p_operation text,
  p_contact_id uuid default null,
  p_expected_revision bigint default null,
  p_subject_mxid text default null,
  p_alias text default null,
  p_relationship text default null,
  p_note text default null,
  p_patch jsonb default null,
  p_via text default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_owner uuid;
begin
  if p_operation is null or p_operation not in ('list', 'read', 'save', 'update', 'remove') then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  v_owner := (atum.matrix_resolve_principal(p_issuer, p_subject)->>'principal')::uuid;

  case p_operation
    when 'list' then
      return atum.contact_list(v_owner);
    when 'read' then
      return atum.contact_read(v_owner, p_contact_id);
    when 'save' then
      return atum.contact_save(
        v_owner,
        p_expected_revision,
        p_subject_mxid,
        p_alias,
        p_relationship,
        p_note,
        p_via
      );
    when 'update' then
      return atum.contact_update(
        v_owner,
        p_contact_id,
        p_expected_revision,
        p_patch,
        p_via
      );
    when 'remove' then
      return atum.contact_remove(v_owner, p_contact_id, p_expected_revision);
  end case;
end $$;

-- ── 3. Company people & roles single-RPC wrapper (2 -> 1 RPC) ────────────────────────────────

create or replace function atum.company_people_roles_admitted(
  p_issuer text,
  p_subject text,
  p_operation text,
  p_company uuid,
  p_member_ref text default null,
  p_expected_revision bigint default null,
  p_patch jsonb default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_actor uuid;
begin
  if p_operation is null or p_operation not in ('read', 'write') then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  v_actor := (atum.matrix_resolve_principal(p_issuer, p_subject)->>'principal')::uuid;

  if p_operation = 'read' then
    return atum.company_people_roles_read(v_actor, p_company);
  end if;

  return atum.company_member_description_write(
    v_actor,
    p_company,
    p_member_ref,
    p_expected_revision,
    p_patch
  );
end $$;

-- ── 4. Company bot fleet single-RPC wrapper (2 -> 1 RPC) ─────────────────────────────────────

create or replace function atum.company_bot_fleet_admitted(
  p_issuer text,
  p_subject text,
  p_operation text,
  p_company uuid,
  p_bot uuid default null,
  p_channel uuid default null,
  p_member uuid default null,
  p_expected_revision bigint default null,
  p_input jsonb default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_actor uuid;
begin
  if p_operation is null or p_operation not in (
    'company_bot_list',
    'company_bot_create',
    'company_bot_ensure_default_cos',
    'company_bot_update',
    'company_bot_retire',
    'company_bot_channel_admit',
    'company_bot_channel_revoke',
    'company_channel_lead_set',
    'company_channel_lead_remove'
  ) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  v_actor := (atum.matrix_resolve_principal(p_issuer, p_subject)->>'principal')::uuid;

  case p_operation
    when 'company_bot_list' then
      return atum.company_bot_list(v_actor, p_company);
    when 'company_bot_create' then
      return atum.company_bot_create(v_actor, p_company, p_input);
    when 'company_bot_ensure_default_cos' then
      return atum.company_bot_ensure_default_cos(v_actor, p_company);
    when 'company_bot_update' then
      return atum.company_bot_update(v_actor, p_company, p_bot, p_expected_revision, p_input);
    when 'company_bot_retire' then
      return atum.company_bot_retire(v_actor, p_company, p_bot, p_expected_revision);
    when 'company_bot_channel_admit' then
      return atum.company_bot_channel_admit(v_actor, p_company, p_bot, p_channel, p_expected_revision);
    when 'company_bot_channel_revoke' then
      return atum.company_bot_channel_revoke(v_actor, p_company, p_bot, p_channel, p_expected_revision);
    when 'company_channel_lead_set' then
      return atum.company_channel_lead_set(v_actor, p_company, p_channel, p_member, p_expected_revision);
    when 'company_channel_lead_remove' then
      return atum.company_channel_lead_remove(v_actor, p_company, p_channel, p_member, p_expected_revision);
  end case;
end $$;

-- ── 5. Company board Wave A single-RPC wrapper (2 -> 1 RPC) ──────────────────────────────────

create or replace function atum.company_board_wave_a_admitted(
  p_issuer text,
  p_subject text,
  p_method text,
  p_company uuid,
  p_card uuid default null,
  p_input jsonb default '{}'::jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_actor uuid;
begin
  if p_method is null or p_method not in ('read', 'views', 'card', 'approval', 'dispatch') then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  v_actor := (atum.matrix_resolve_principal(p_issuer, p_subject)->>'principal')::uuid;

  case p_method
    when 'read' then
      return atum.company_board_wave_a_read(v_actor, p_company, p_input);
    when 'views' then
      return atum.company_board_wave_a_views(v_actor, p_company, p_input);
    when 'card' then
      return atum.company_board_wave_a_card(v_actor, p_company, p_card, p_input);
    when 'approval' then
      return atum.company_board_wave_a_approval(v_actor, p_company, p_card, p_input);
    when 'dispatch' then
      return atum.company_board_wave_a_dispatch(v_actor, p_company, p_card, p_input);
  end case;
end $$;

-- ── 6. Company Base Mac status/clear single-RPC wrapper (2 -> 1 RPC) ─────────────────────────

create or replace function atum.company_base_mac_admitted(
  p_issuer text,
  p_subject text,
  p_operation text,
  p_company uuid,
  p_expected_epoch bigint default null,
  p_heartbeat_max_age_seconds integer default 300
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_identity jsonb;
  v_actor uuid;
begin
  if p_operation is null or p_operation not in ('status', 'clear') then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  begin
    v_identity := atum.matrix_resolve_principal(p_issuer, p_subject);
  exception when others then
    if sqlerrm = 'matrix_denied' then
      return pg_catalog.jsonb_build_object('ok', false, 'error', 'authority_denied');
    elsif sqlerrm = 'matrix_invalid' then
      return pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
    end if;
    raise;
  end;
  v_actor := (v_identity->>'principal')::uuid;

  -- Preserve legacy precedence: invalid companyId returns authority_denied after principal resolution.
  if p_company is null then
    return pg_catalog.jsonb_build_object('ok', false, 'error', 'authority_denied');
  end if;

  if p_operation = 'status' then
    return atum.company_base_mac_status(v_actor, p_company, p_heartbeat_max_age_seconds);
  end if;

  return atum.company_base_mac_clear(v_actor, p_company, p_expected_epoch);
end $$;

-- ── 7. Chat memory list single-RPC wrapper (2 -> 1 RPC) ──────────────────────────────────────

create or replace function atum.chat_memory_list_admitted(
  p_issuer text,
  p_subject text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_identity jsonb;
  v_owner uuid;
  v_result jsonb;
begin
  begin
    v_identity := atum.matrix_resolve_principal(p_issuer, p_subject);
  exception when others then
    if sqlerrm = 'matrix_denied' then
      raise exception 'chat_memory_denied' using errcode = '42501';
    elsif sqlerrm = 'matrix_invalid' then
      raise exception 'chat_memory_invalid' using errcode = '22023';
    end if;
    raise;
  end;
  v_owner := (v_identity->>'principal')::uuid;
  v_result := atum.chat_memory_list(v_owner);

  return pg_catalog.jsonb_build_object(
    'ownerPrincipal', v_owner,
    'result', v_result
  );
end $$;

-- ── 8. Grants ────────────────────────────────────────────────────────────────────────────────
revoke all on function
  atum.matrix_app_connection_states_batch(uuid, uuid[]),
  atum.matrix_contacts_admitted(text, text, text, uuid, bigint, text, text, text, text, jsonb, text),
  atum.company_people_roles_admitted(text, text, text, uuid, text, bigint, jsonb),
  atum.company_bot_fleet_admitted(text, text, text, uuid, uuid, uuid, uuid, bigint, jsonb),
  atum.company_board_wave_a_admitted(text, text, text, uuid, uuid, jsonb),
  atum.company_base_mac_admitted(text, text, text, uuid, bigint, integer),
  atum.chat_memory_list_admitted(text, text)
from public, anon, authenticated, ledger_service, atum_drive_ingress, atum_ratelimit_preparer, service_role;

grant execute on function
  atum.matrix_app_connection_states_batch(uuid, uuid[]),
  atum.matrix_contacts_admitted(text, text, text, uuid, bigint, text, text, text, text, jsonb, text),
  atum.company_people_roles_admitted(text, text, text, uuid, text, bigint, jsonb),
  atum.company_bot_fleet_admitted(text, text, text, uuid, uuid, uuid, uuid, bigint, jsonb),
  atum.company_board_wave_a_admitted(text, text, text, uuid, uuid, jsonb),
  atum.company_base_mac_admitted(text, text, text, uuid, bigint, integer),
  atum.chat_memory_list_admitted(text, text)
to service_role;

notify pgrst, 'reload schema';
commit;
