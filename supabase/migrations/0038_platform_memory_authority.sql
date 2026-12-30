-- Server-owned classification and app-version authority for platform memory.
--
-- Keep the legacy signature executable during one compatibility window so
-- already-pinned writers remain route-compatible across a migrations-first
-- deploy and shell rollback. It is replaced below with a conformant wrapper;
-- the next F0-allocated cleanup migration may revoke it only after the new
-- route has completed its rollback window.

-- Preserve the already-shipped subject-binding/idempotency implementation as
-- a private core. Both compatibility and versioned entrypoints call it only
-- after the new classification/conformance gate has passed.
alter function atum.promote_app_memory_entry(
  uuid, uuid, text, text, text, text, date, text
) rename to promote_bound_app_memory_entry;
revoke all on function atum.promote_bound_app_memory_entry(
  uuid, uuid, text, text, text, text, date, text
) from public, anon, authenticated, service_role;
comment on function atum.promote_bound_app_memory_entry(
  uuid, uuid, text, text, text, text, date, text
) is
  'Private bound-write core. Call only through a server-classifying, conformance-checking memory promotion authority.';

-- Repair entries written while sensitivity was app-selected. Category is the
-- authoritative classifier; source_date remains the app's claim and is not
-- used for this repair or as a receipt timestamp.
-- The trigger is relaxed only for this transaction-scoped repair. Its original
-- rule continues to reject every UPDATE attributed to a disabled source app.
alter table atum.memory_entries disable trigger memory_entries_enforce_provenance;
update atum.memory_entries
set sensitivity = 'sensitive'
where category in ('health', 'concern', 'spiritual')
  and sensitivity <> 'sensitive';
alter table atum.memory_entries enable trigger memory_entries_enforce_provenance;

alter table atum.memory_entries
  add constraint memory_entries_protected_category_floor
  check (category not in ('health', 'concern', 'spiritual') or sensitivity = 'sensitive')
  not valid;
alter table atum.memory_entries
  validate constraint memory_entries_protected_category_floor;

create function atum.promote_conformant_app_memory_entry(
  writer_app_id uuid,
  subject_user_id uuid,
  entry_content text,
  entry_category text,
  entry_sensitivity text,
  entry_source_kind text,
  entry_source_date date,
  entry_promotion_key text,
  declared_protocol_version integer
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  writer atum.apps%rowtype;
  active_version atum.app_versions%rowtype;
  category_value atum.memory_category;
  sensitivity_value atum.memory_sensitivity;
  server_sensitivity atum.memory_sensitivity;
begin
  select * into writer
  from atum.apps app
  where app.id = writer_app_id
    and app.status = 'active'
  for share;
  if writer.id is null then
    raise exception 'unauthorized_memory_app' using errcode = '42501';
  end if;

  if writer.active_version_id is null then
    raise exception 'memory_app_conformance_required' using errcode = '55000';
  end if;
  select * into active_version
  from atum.app_versions version_entry
  where version_entry.id = writer.active_version_id
    and version_entry.app_id = writer.id
  for share;
  if active_version.id is null
     or active_version.status <> 'approved'
     or active_version.conformance_status <> 'passed' then
    raise exception 'memory_app_conformance_required' using errcode = '55000';
  end if;
  if declared_protocol_version is null
     or declared_protocol_version <> active_version.protocol_version then
    raise exception 'memory_protocol_version_mismatch' using errcode = '22023';
  end if;

  begin
    category_value := entry_category::atum.memory_category;
  exception when invalid_text_representation then
    raise exception 'invalid_memory_category' using errcode = '22023';
  end;
  begin
    sensitivity_value := entry_sensitivity::atum.memory_sensitivity;
  exception when invalid_text_representation then
    raise exception 'invalid_memory_sensitivity' using errcode = '22023';
  end;
  server_sensitivity := case
    when category_value in ('health', 'concern', 'spiritual') then 'sensitive'::atum.memory_sensitivity
    when sensitivity_value = 'sensitive' then 'sensitive'::atum.memory_sensitivity
    else 'normal'::atum.memory_sensitivity
  end;

  return atum.promote_bound_app_memory_entry(
    writer.id,
    subject_user_id,
    entry_content,
    category_value::text,
    server_sensitivity::text,
    entry_source_kind,
    entry_source_date,
    entry_promotion_key
  );
end;
$$;

comment on function atum.promote_conformant_app_memory_entry(
  uuid, uuid, text, text, text, text, date, text, integer
) is
  'Only app-facing memory promotion authority. Server classification is a floor: protected categories are sensitive and clients may raise others. Every writer requires a non-null approved, conformant active version pin matching Atum-App-Protocol-Version.';

revoke all on function atum.promote_conformant_app_memory_entry(
  uuid, uuid, text, text, text, text, date, text, integer
) from public, anon, authenticated;
grant execute on function atum.promote_conformant_app_memory_entry(
  uuid, uuid, text, text, text, text, date, text, integer
) to service_role;

-- Expand/contract compatibility wrapper. Old shell releases have no separate
-- app-version header, so the server supplies only the already-approved active
-- version's protocol assertion. All subject binding, classification, and
-- conformance checks still run in the new authority. This wrapper is temporary
-- rollback support, not a second long-term app contract.
create function atum.promote_app_memory_entry(
  writer_app_id uuid,
  subject_user_id uuid,
  entry_content text,
  entry_category text,
  entry_sensitivity text,
  entry_source_kind text,
  entry_source_date date,
  entry_promotion_key text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  pinned_protocol integer;
begin
  if not exists (
    select 1 from atum.apps app
    where app.id = writer_app_id and app.status = 'active'
  ) then
    raise exception 'unauthorized_memory_app' using errcode = '42501';
  end if;

  select version_entry.protocol_version into pinned_protocol
  from atum.apps app
  join atum.app_versions version_entry
    on version_entry.id = app.active_version_id
   and version_entry.app_id = app.id
  where app.id = writer_app_id
    and version_entry.status = 'approved'
    and version_entry.conformance_status = 'passed';
  if pinned_protocol is null then
    raise exception 'memory_app_conformance_required' using errcode = '55000';
  end if;

  return atum.promote_conformant_app_memory_entry(
    writer_app_id,
    subject_user_id,
    entry_content,
    entry_category,
    entry_sensitivity,
    entry_source_kind,
    entry_source_date,
    entry_promotion_key,
    pinned_protocol
  );
end;
$$;

comment on function atum.promote_app_memory_entry(
  uuid, uuid, text, text, text, text, date, text
) is
  'Temporary rollback-compatible wrapper around conformant memory promotion. Uses only the server-pinned approved/passed protocol version; revoke after the new route rollback window closes.';

revoke all on function atum.promote_app_memory_entry(
  uuid, uuid, text, text, text, text, date, text
) from public, anon, authenticated;
grant execute on function atum.promote_app_memory_entry(
  uuid, uuid, text, text, text, text, date, text
) to service_role;
