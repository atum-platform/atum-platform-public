-- REQ-PETS-TO-WORK-01 Slice P1: owner-level Work pet selection, visit, and catalog.
-- Additive migration: widens account_preferences to carry snapshot.work.pet on the
-- owner-principal row (NOT VALID under a bounded lock_timeout; validated in follow-up
-- migration 0609_work_pet_validate.sql under SHARE UPDATE EXCLUSIVE so both files are
-- single-transaction and safely retryable), reads through from the active primary
-- assistant without writing, binds Work-first visits onto the primary assistant on
-- creation so older /agents/{id}/pet* clients keep visiting access, and leaves all
-- per-assistant routes, functions, and matrix_seed_default_pet unchanged.
begin;
set local lock_timeout = '5s';

create or replace function atum_private.valid_account_preferences(value jsonb)
returns boolean language plpgsql immutable set search_path = '' as $$
declare item record; setting jsonb;
begin
  if value is null or jsonb_typeof(value) <> 'object' or octet_length(value::text) > 32768
    or value - array['schema_version','app','roster','chat_pins','assistants','work'] <> '{}'::jsonb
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
  if value ? 'work' then
    setting := value->'work';
    if jsonb_typeof(setting) <> 'object' or setting - array['pet'] <> '{}'::jsonb or not (setting ? 'pet')
      or jsonb_typeof(setting->'pet') <> 'object' or (setting->'pet') - array['ref','enabled','scale'] <> '{}'::jsonb
      or not ((setting->'pet') ?& array['ref','enabled','scale']) or not atum_private.valid_account_preferences_pet(setting->'pet'->'ref')
      or jsonb_typeof(setting->'pet'->'enabled') <> 'boolean' or jsonb_typeof(setting->'pet'->'scale') <> 'number'
      or (setting->'pet'->>'scale')::numeric < 0.1 or (setting->'pet'->>'scale')::numeric > 3 then return false; end if;
  end if;
  return true;
end;
$$;

alter table atum_private.account_preferences
  drop constraint account_preferences_matrix_scope,
  add constraint account_preferences_matrix_scope check (
    owner_principal is null or (
      snapshot - array['schema_version','assistants','app','work'] = '{}'::jsonb
      and (not snapshot ? 'app' or (
        jsonb_typeof(snapshot->'app') = 'object'
        and (snapshot->'app') - array['pet_roaming'] = '{}'::jsonb
        and (not (snapshot->'app') ? 'pet_roaming' or jsonb_typeof(snapshot->'app'->'pet_roaming') = 'boolean')
      ))
      and (not snapshot ? 'work' or (
        jsonb_typeof(snapshot->'work') = 'object'
        and (snapshot->'work') - array['pet'] = '{}'::jsonb
        and (snapshot->'work') ? 'pet'
      ))
    )
  ) not valid;

-- Owner-level pet access for Work: reuses matrix_pet_access (0171) for all ownership
-- checks and p_assets bounds, and additionally honors an owner-level Gigi visit row
-- whose assistant column is null (when Work started a visit before an assistant existed).
create function atum_private.matrix_work_pet_access(p_owner uuid, p_ref jsonb, p_assets jsonb)
returns text language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare v atum_private.matrix_pet_visits; access text;
begin
  select * into v from atum_private.matrix_pet_visits where owner = p_owner;
  access := atum_private.matrix_pet_access(p_owner, v.assistant, p_ref, p_assets);
  if access is not null then return access; end if;
  if p_ref->>'kind' = 'bundled' and p_ref->>'slug' = 'gigi'
    and v.owner is not null and v.assistant is null
    and v.started_at is not null and now() < v.ends_at then
    return 'visiting';
  end if;
  return null;
end $$;

-- When a person started a Work-first visit before creating their primary assistant,
-- bind that single visit row to the newly created primary assistant while preserving
-- its original started_at/ends_at dates and gift_slugs. Older /agents/{id}/pet* clients
-- (0171) then see the exact same visit for the primary assistant without loosening
-- non-primary assistants or altering matrix_seed_default_pet.
create function atum_private.matrix_work_pet_visit_bind_primary() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if new.owner_principal is null or not new.is_default then return new; end if;
  if exists(select 1 from atum.principals o where o.id = new.owner_principal and o.kind = 'organization') then
    return new;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('matrix-prefs:'||new.owner_principal::text, 149));
  update atum_private.matrix_pet_visits
    set assistant = new.principal
    where owner = new.owner_principal and assistant is null;
  return new;
end $$;

create trigger matrix_work_pet_visit_bind_primary after insert on atum.assistants
  for each row execute function atum_private.matrix_work_pet_visit_bind_primary();

-- Read-only owner-level Work pet selection. When snapshot.work.pet is absent, reads
-- through from the owner's active primary assistant (provenance = 'inherited') without
-- writing anything. When neither is present (or the referenced pet is not usable),
-- returns pet = null so the client defaults to bundled Gigi.
create function atum.matrix_work_pet_read(p_owner uuid, p_assets jsonb)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  f atum_private.account_preferences;
  v atum_private.matrix_pet_visits;
  primary_agent uuid;
  pet jsonb;
  provenance text;
  access text;
begin
  perform atum_private.matrix_pet_owner(p_owner);
  select * into f from atum_private.account_preferences where owner_principal = p_owner;
  select * into v from atum_private.matrix_pet_visits where owner = p_owner;
  if f.snapshot ? 'work' then
    pet := f.snapshot->'work'->'pet';
    provenance := coalesce(f.pet_provenance->>'work', 'explicit');
  else
    select a.principal into primary_agent
      from atum.assistants a
      where a.owner_principal = p_owner and a.is_default and a.status = 'active';
    if primary_agent is not null and f.snapshot->'assistants'->primary_agent::text ? 'pet' then
      pet := f.snapshot->'assistants'->primary_agent::text->'pet';
      provenance := 'inherited';
    end if;
  end if;
  access := atum_private.matrix_work_pet_access(p_owner, pet->'ref', p_assets);
  if pet is not null and pet->'ref' <> 'null'::jsonb and access is null then
    pet := null;
    provenance := null;
  end if;
  return jsonb_build_object(
    'owner', p_owner,
    'revision', coalesce(f.revision, 0),
    'pet', pet,
    'provenance', case when pet is null then null else to_jsonb(provenance) end,
    'access', access,
    'visitEndsAt', case when access = 'visiting' then v.ends_at else null end,
    'serverTime', now()
  );
end $$;

-- Revision-fenced CAS write to snapshot.work.pet on the owner-principal row.
-- Preserves snapshot.assistants, snapshot.app, and all per-assistant provenance entries.
create function atum.matrix_work_pet_write(p_owner uuid, expected_revision bigint, new_pet jsonb, p_assets jsonb)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  f atum_private.account_preferences;
  next_snapshot jsonb;
  access text;
begin
  perform atum_private.matrix_pet_owner(p_owner);
  if expected_revision is null or expected_revision < 0 or expected_revision > 9007199254740991 or new_pet is null
    or not atum_private.valid_account_preferences(jsonb_build_object('schema_version', 1,
      'work', jsonb_build_object('pet', new_pet))) then
    raise exception 'matrix_invalid';
  end if;
  access := atum_private.matrix_work_pet_access(p_owner, new_pet->'ref', p_assets);
  if new_pet->'ref' <> 'null'::jsonb and access is null then
    raise exception 'pet_not_owned' using errcode = 'PT409';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('matrix-prefs:'||p_owner::text, 149));
  select * into f from atum_private.account_preferences where owner_principal = p_owner for update;
  if coalesce(f.revision, 0) <> expected_revision then
    raise exception 'revision_conflict' using errcode = 'PT409';
  end if;
  if f.revision is not null
    and f.snapshot->'work'->'pet' = new_pet
    and f.pet_provenance->>'work' = 'explicit' then
    return atum.matrix_work_pet_read(p_owner, p_assets);
  end if;
  next_snapshot := coalesce(f.snapshot, '{"schema_version":1}'::jsonb)
    || jsonb_build_object('schema_version', 1, 'work', jsonb_build_object('pet', new_pet));
  insert into atum_private.account_preferences(owner_principal, revision, snapshot, pet_provenance)
    values (p_owner, 1, next_snapshot, jsonb_build_object('work', 'explicit'))
    on conflict (owner_principal) do update set
      revision = atum_private.account_preferences.revision + 1,
      snapshot = excluded.snapshot,
      pet_provenance = atum_private.account_preferences.pet_provenance || excluded.pet_provenance,
      updated_at = now();
  return atum.matrix_work_pet_read(p_owner, p_assets);
end $$;

-- Owner-level Work Gigi visit start. Shares the single per-owner visit ledger row with
-- matrix_pet_visit_start (0171) so a person cannot start a second free visit, and works
-- even before the owner has created a primary assistant.
create function atum.matrix_work_pet_visit_start(p_owner uuid)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare primary_agent uuid; v atum_private.matrix_pet_visits;
begin
  perform atum_private.matrix_pet_owner(p_owner);
  perform pg_advisory_xact_lock(hashtextextended('matrix-prefs:'||p_owner::text, 149));
  select a.principal into primary_agent
    from atum.assistants a
    where a.owner_principal = p_owner and a.is_default and a.status = 'active';
  insert into atum_private.matrix_pet_visits(owner, assistant, started_at, ends_at)
    values (p_owner, primary_agent, now(), now() + interval '7 days')
    on conflict (owner) do update
      set started_at = case when atum_private.matrix_pet_visits.started_at is null
          and not ('gigi' = any(atum_private.matrix_pet_visits.gift_slugs))
        then now() else atum_private.matrix_pet_visits.started_at end,
        ends_at = case when atum_private.matrix_pet_visits.started_at is null
          and not ('gigi' = any(atum_private.matrix_pet_visits.gift_slugs))
        then now() + interval '7 days' else atum_private.matrix_pet_visits.ends_at end,
        assistant = coalesce(atum_private.matrix_pet_visits.assistant, excluded.assistant)
      where (atum_private.matrix_pet_visits.started_at is null
          and not ('gigi' = any(atum_private.matrix_pet_visits.gift_slugs)))
        or (atum_private.matrix_pet_visits.assistant is null and excluded.assistant is not null);
  select * into v from atum_private.matrix_pet_visits where owner = p_owner;
  return jsonb_build_object('startedAt', v.started_at, 'endsAt', v.ends_at, 'serverTime', now());
end $$;

-- Owner-level Work pet catalog (bundled house pets, personal hatched library, and visit state)
-- without requiring an assistant principal.
create function atum.matrix_work_pet_catalog(p_owner uuid, p_assets jsonb)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v atum_private.matrix_pet_visits; access text; items jsonb := '[]'; slug text;
begin
  perform atum_private.matrix_pet_owner(p_owner);
  select * into v from atum_private.matrix_pet_visits where owner = p_owner;
  foreach slug in array array['gigi','cookie','mochi','bailey'] loop
    access := atum_private.matrix_work_pet_access(p_owner, jsonb_build_object('kind','bundled','slug',slug), p_assets);
    items := items || jsonb_build_array(jsonb_build_object(
      'ref', jsonb_build_object('kind','bundled','slug',slug),
      'slug', slug,
      'name', initcap(slug),
      'access', coalesce(access, 'available'),
      'visitEndsAt', case when access = 'visiting' then v.ends_at else null end
    ));
  end loop;
  access := atum_private.matrix_work_pet_access(p_owner, jsonb_build_object('kind','bundled','slug','gigi'), p_assets);
  return jsonb_build_object(
    'owner', p_owner,
    'serverTime', now(),
    'items', items,
    'personal', atum.matrix_pet_library(p_owner, p_assets)->'pets',
    'visit', jsonb_build_object(
      'state', case when access = 'owned' then 'owned'
        when access = 'visiting' then 'visiting'
        when v.ends_at is not null and v.ends_at <= now() then 'expired'
        else 'none' end,
      'startedAt', v.started_at,
      'endsAt', v.ends_at
    )
  );
end $$;

revoke all on function atum_private.valid_account_preferences(jsonb),
  atum_private.matrix_work_pet_access(uuid, jsonb, jsonb),
  atum_private.matrix_work_pet_visit_bind_primary()
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

revoke all on function atum.matrix_work_pet_read(uuid, jsonb),
  atum.matrix_work_pet_write(uuid, bigint, jsonb, jsonb),
  atum.matrix_work_pet_visit_start(uuid),
  atum.matrix_work_pet_catalog(uuid, jsonb)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

grant execute on function atum.matrix_work_pet_read(uuid, jsonb),
  atum.matrix_work_pet_write(uuid, bigint, jsonb, jsonb),
  atum.matrix_work_pet_visit_start(uuid),
  atum.matrix_work_pet_catalog(uuid, jsonb)
  to service_role;

commit;
