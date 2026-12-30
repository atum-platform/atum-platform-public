-- Same portable-preferences authority, with disjoint Matrix ownership.
-- No legacy row is migrated; GET never seeds defaults or reads executor homes.
begin;

alter table atum_private.account_preferences drop constraint account_preferences_pkey;
alter table atum_private.account_preferences alter column account_id drop not null;
alter table atum_private.account_preferences
  add column owner_principal uuid references atum.principals(id) on delete cascade,
  add column pet_provenance jsonb not null default '{}'::jsonb,
  add constraint account_preferences_one_owner check (num_nonnulls(account_id,owner_principal)=1),
  add constraint account_preferences_account_key unique(account_id),
  add constraint account_preferences_principal_key unique(owner_principal),
  add constraint account_preferences_matrix_scope check (owner_principal is null or
    snapshot - array['schema_version','assistants'] = '{}'::jsonb);

-- Share existing shape validation; additional source types remain unavailable
-- until their principal-owned content/grant boundary is implemented.
create function atum_private.valid_matrix_pet(value jsonb) returns boolean
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
begin
  if not atum_private.valid_account_preferences(jsonb_build_object('schema_version',1,
    'assistants',jsonb_build_object('14900000-0000-4000-8000-000000000001',jsonb_build_object('pet',value))))
    then return false; end if;
  return value->'ref' = 'null'::jsonb or
    (value->'ref'->>'kind' = 'bundled' and value->'ref'->>'slug' in ('gigi','cookie','bailey','mochi'));
end $$;
revoke all on function atum_private.valid_matrix_pet(jsonb) from public,anon,authenticated,service_role;

create function atum.matrix_read_agent_pet(p_owner uuid,p_assistant uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; prefs atum_private.account_preferences;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  select * into prefs from atum_private.account_preferences where owner_principal=p_owner;
  return jsonb_build_object('owner',p_owner,'agent',a.principal,'revision',coalesce(prefs.revision,0),
    'pet',prefs.snapshot->'assistants'->a.principal::text->'pet',
    'provenance',prefs.pet_provenance->a.principal::text);
end $$;

create function atum.matrix_write_agent_pet(p_owner uuid,p_assistant uuid,expected_revision bigint,new_pet jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; prefs atum_private.account_preferences; next_snapshot jsonb;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  if expected_revision is null or expected_revision<0 or expected_revision>9007199254740991 or new_pet is null or
    not atum_private.valid_account_preferences(jsonb_build_object('schema_version',1,
      'assistants',jsonb_build_object(a.principal::text,jsonb_build_object('pet',new_pet)))) then
    raise exception 'matrix_invalid'; end if;
  if not atum_private.valid_matrix_pet(new_pet) then
    raise exception 'pet_reference_unavailable' using errcode='PT409'; end if;
  perform pg_advisory_xact_lock(hashtextextended('matrix-prefs:'||p_owner::text,149));
  select * into prefs from atum_private.account_preferences where owner_principal=p_owner for update;
  if coalesce(prefs.revision,0)<>expected_revision then
    raise exception 'revision_conflict' using errcode='PT409'; end if;
  -- A same-revision no-op stays unchanged. Even an identical stale write must
  -- refresh first; a default still needs an explicit transition.
  if prefs.revision=expected_revision
    and prefs.snapshot->'assistants'->a.principal::text->'pet'=new_pet
    and prefs.pet_provenance->>a.principal::text='explicit' then
    return atum.matrix_read_agent_pet(p_owner,p_assistant);
  end if;
  next_snapshot:=jsonb_build_object('schema_version',1,'assistants',
    coalesce(prefs.snapshot->'assistants','{}'::jsonb)||jsonb_build_object(a.principal::text,jsonb_build_object('pet',new_pet)));
  insert into atum_private.account_preferences(owner_principal,revision,snapshot,pet_provenance)
    values(p_owner,1,next_snapshot,jsonb_build_object(a.principal::text,'explicit'))
    on conflict(owner_principal) do update set revision=atum_private.account_preferences.revision+1,
      snapshot=excluded.snapshot,pet_provenance=atum_private.account_preferences.pet_provenance||excluded.pet_provenance,
      updated_at=now();
  return atum.matrix_read_agent_pet(p_owner,p_assistant);
end $$;

-- INSERT into the canonical assistant registry is the creation event. Existing
-- defaults are deliberately not backfilled. Imported/non-default agents and
-- legacy assistants get no default; reads/new devices never invoke this trigger.
create function atum_private.matrix_seed_default_pet() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prefs atum_private.account_preferences; initial_pet jsonb;
begin
  if new.owner_principal is null or not new.is_default then return new; end if;
  perform pg_advisory_xact_lock(hashtextextended('matrix-prefs:'||new.owner_principal::text,149));
  select * into prefs from atum_private.account_preferences where owner_principal=new.owner_principal for update;
  if prefs.snapshot->'assistants' ? new.principal::text then return new; end if;
  initial_pet:=jsonb_build_object('pet',jsonb_build_object('ref',jsonb_build_object('kind','bundled','slug','gigi'),
    'enabled',true,'scale',1));
  insert into atum_private.account_preferences(owner_principal,revision,snapshot,pet_provenance)
    values(new.owner_principal,1,jsonb_build_object('schema_version',1,'assistants',jsonb_build_object(new.principal::text,initial_pet)),
      jsonb_build_object(new.principal::text,'default'))
    on conflict(owner_principal) do update set revision=atum_private.account_preferences.revision+1,
      snapshot=jsonb_build_object('schema_version',1,'assistants',coalesce(atum_private.account_preferences.snapshot->'assistants','{}'::jsonb)
        ||(excluded.snapshot->'assistants')),
      pet_provenance=atum_private.account_preferences.pet_provenance||excluded.pet_provenance,updated_at=now();
  return new;
end $$;
create trigger matrix_seed_default_pet after insert on atum.assistants
  for each row execute function atum_private.matrix_seed_default_pet();
revoke all on function atum_private.matrix_seed_default_pet() from public,anon,authenticated,service_role;
revoke all on function atum.matrix_read_agent_pet(uuid,uuid),
  atum.matrix_write_agent_pet(uuid,uuid,bigint,jsonb) from public,anon,authenticated;
grant execute on function atum.matrix_read_agent_pet(uuid,uuid),
  atum.matrix_write_agent_pet(uuid,uuid,bigint,jsonb) to service_role;
commit;
