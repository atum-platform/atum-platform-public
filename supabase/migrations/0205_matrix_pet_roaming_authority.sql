-- Matrix-owned, server-read roaming preference.  This is source only: the
-- route derives the owner from MAS and never seeds or writes this setting.
begin;

alter table atum_private.account_preferences drop constraint account_preferences_matrix_scope;
alter table atum_private.account_preferences add constraint account_preferences_matrix_scope check (
  owner_principal is null or (
    snapshot - array['schema_version','assistants','app'] = '{}'::jsonb
    and (not snapshot ? 'app' or (
      jsonb_typeof(snapshot->'app') = 'object'
      and (snapshot->'app') - array['pet_roaming'] = '{}'::jsonb
      and (not (snapshot->'app') ? 'pet_roaming' or jsonb_typeof(snapshot->'app'->'pet_roaming') = 'boolean')
    ))
  )
);

create function atum.matrix_pet_roaming_read(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare f atum_private.account_preferences;
begin
  perform atum_private.matrix_pet_owner(p_owner);
  select * into f from atum_private.account_preferences where owner_principal=p_owner;
  return jsonb_build_object('owner',p_owner,'revision',coalesce(f.revision,0),
    'petRoaming',coalesce((f.snapshot->'app'->>'pet_roaming')::boolean,true));
end $$;
revoke all on function atum.matrix_pet_roaming_read(uuid) from public,anon,authenticated;
grant execute on function atum.matrix_pet_roaming_read(uuid) to service_role;

-- Preserve the one allowed app flag while existing assistant pet choices change.
create or replace function atum.matrix_pet_write(p_owner uuid,p_assistant uuid,expected_revision bigint,new_pet jsonb,p_assets jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; f atum_private.account_preferences; next_snapshot jsonb;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  if expected_revision is null or expected_revision<0 or expected_revision>9007199254740991 or new_pet is null or
    not atum_private.valid_account_preferences(jsonb_build_object('schema_version',1,'assistants',
      jsonb_build_object(a.principal::text,jsonb_build_object('pet',new_pet)))) then raise exception 'matrix_invalid'; end if;
  if new_pet->'ref'<>'null'::jsonb and atum_private.matrix_pet_access(p_owner,a.principal,new_pet->'ref',p_assets) is null then
    raise exception 'pet_not_owned' using errcode='42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('matrix-prefs:'||p_owner::text,149));
  select * into f from atum_private.account_preferences where owner_principal=p_owner for update;
  if coalesce(f.revision,0)<>expected_revision then raise exception 'revision_conflict' using errcode='PT409'; end if;
  if f.snapshot->'assistants'->a.principal::text->'pet'=new_pet and f.pet_provenance->>a.principal::text='explicit' then
    return atum.matrix_pet_read(p_owner,p_assistant,p_assets); end if;
  next_snapshot:=coalesce(f.snapshot,'{}'::jsonb)||jsonb_build_object('schema_version',1,'assistants',coalesce(f.snapshot->'assistants','{}'::jsonb)
    ||jsonb_build_object(a.principal::text,jsonb_build_object('pet',new_pet)));
  insert into atum_private.account_preferences(owner_principal,revision,snapshot,pet_provenance)
    values(p_owner,1,next_snapshot,jsonb_build_object(a.principal::text,'explicit'))
    on conflict(owner_principal) do update set revision=atum_private.account_preferences.revision+1,snapshot=excluded.snapshot,
      pet_provenance=atum_private.account_preferences.pet_provenance||excluded.pet_provenance,updated_at=now();
  return atum.matrix_pet_read(p_owner,p_assistant,p_assets);
end $$;

create or replace function atum_private.matrix_seed_default_pet() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare f atum_private.account_preferences; initial_pet jsonb;
begin
  if new.owner_principal is null or not new.is_default then return new; end if;
  perform pg_advisory_xact_lock(hashtextextended('matrix-prefs:'||new.owner_principal::text,149));
  insert into atum_private.matrix_pet_visits(owner,assistant) values(new.owner_principal,new.principal) on conflict(owner) do nothing;
  select * into f from atum_private.account_preferences where owner_principal=new.owner_principal for update;
  if f.snapshot->'assistants' ? new.principal::text then return new; end if;
  initial_pet:=jsonb_build_object('pet',jsonb_build_object('ref',jsonb_build_object('kind','bundled','slug','gigi'),'enabled',true,'scale',1));
  insert into atum_private.account_preferences(owner_principal,revision,snapshot,pet_provenance)
    values(new.owner_principal,1,jsonb_build_object('schema_version',1,'assistants',jsonb_build_object(new.principal::text,initial_pet)),
      jsonb_build_object(new.principal::text,'default'))
    on conflict(owner_principal) do update set revision=atum_private.account_preferences.revision+1,
      snapshot=atum_private.account_preferences.snapshot||jsonb_build_object('schema_version',1,'assistants',coalesce(atum_private.account_preferences.snapshot->'assistants','{}'::jsonb)
        ||(excluded.snapshot->'assistants')),pet_provenance=atum_private.account_preferences.pet_provenance||excluded.pet_provenance,updated_at=now();
  return new;
end $$;

commit;
