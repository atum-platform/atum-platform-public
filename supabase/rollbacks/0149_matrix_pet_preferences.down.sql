-- No data-dropping rollback after Matrix preferences have been created.
-- Export/preserve and forward-fix instead; never silently erase saved choices.
begin;
lock table atum_private.account_preferences in access exclusive mode;
do $$begin
  if exists(select 1 from atum_private.account_preferences where owner_principal is not null) then
    raise exception 'Matrix pet preferences exist; preserve them and forward-fix';
  end if;
end$$;
drop trigger matrix_seed_default_pet on atum.assistants;
drop function atum_private.matrix_seed_default_pet();
drop function atum.matrix_write_agent_pet(uuid,uuid,bigint,jsonb);
drop function atum.matrix_read_agent_pet(uuid,uuid);
drop function atum_private.valid_matrix_pet(jsonb);
alter table atum_private.account_preferences
  drop constraint account_preferences_matrix_scope,
  drop constraint account_preferences_one_owner,
  drop constraint account_preferences_principal_key,
  drop constraint account_preferences_account_key,
  drop column owner_principal,
  drop column pet_provenance,
  alter column account_id set not null,
  add constraint account_preferences_pkey primary key(account_id);
commit;
