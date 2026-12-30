-- Rollback for 0641_work_phone_authority_v1.sql (RD-7 Mobile Work v1 — Platform Waves P-0 + P-1).
-- Removes both S10 injections (shutdown in account_deletion_operator_prepare and erase in
-- account_deletion_erase_principal), verifies predecessor markers remain exact and restores
-- both function bodies byte-for-byte, then drops all 0641 RPCs, triggers, helpers, and tables.
begin;
set local lock_timeout = '5s';

-- 1. Remove S10 shutdown injection from account_deletion_operator_prepare.
do $$
declare
  body text;
  restored text;
  call_block text := E'\n perform pg_advisory_xact_lock(hashtextextended(''atum.work-phones:''||p::text,0));\n update atum_private.work_phones set state=''revoked'',revoked_at=clock_timestamp(),revoke_seq=revoke_seq+1\n   where owner_principal=p and state=''active'';';
  marker text := E' update atum_private.device_services set state=''revoked'',revoked_at=clock_timestamp(),revoke_seq=revoke_seq+1\n   where owner_principal=p and state=''active'';';
begin
  body := pg_get_functiondef('atum_private.account_deletion_operator_prepare(uuid,text)'::regprocedure);
  if length(body) - length(replace(body, call_block, '')) <> length(call_block) then
    raise exception '0641 rollback refused: work_phones shutdown hook drift in account_deletion_operator_prepare';
  end if;
  restored := replace(body, call_block, '');
  if position('atum_private.work_phones' in restored) > 0 then
    raise exception '0641 rollback refused: residual work_phones reference remains in account_deletion_operator_prepare';
  end if;
  if length(restored) - length(replace(restored, marker, '')) <> length(marker) then
    raise exception '0641 rollback refused: device_services marker drift after removal';
  end if;
  execute restored;
end $$;

-- 2. Remove S10 erase injection from account_deletion_erase_principal.
do $$
declare
  body text;
  restored text;
  call_line text := E'\n perform atum_private.work_phone_erase_principal(p);';
  call_bare text := 'perform atum_private.work_phone_erase_principal(p);';
  marker text := 'perform atum_private.company_descriptions_erase_principal(p);';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if length(body) - length(replace(body, call_line, '')) <> length(call_line) then
    raise exception '0641 rollback refused: work_phone_erase_principal hook drift in account_deletion_erase_principal';
  end if;
  restored := replace(body, call_line, '');
  if position(call_bare in restored) > 0 then
    raise exception '0641 rollback refused: residual work_phone_erase_principal reference remains';
  end if;
  if length(restored) - length(replace(restored, marker, '')) <> length(marker) then
    raise exception '0641 rollback refused: company_descriptions_erase_principal marker drift after removal';
  end if;
  execute restored;
end $$;

-- 3. Drop service-only RPCs.
drop function atum.work_phone_registration(uuid, uuid);
drop function atum.work_phone_device_identity(uuid, uuid);
drop function atum.work_phone_register(uuid, jsonb, boolean);
drop function atum.work_phone_revoke(uuid, uuid);
drop function atum.work_phone_directory(uuid);
drop function atum.work_phone_host_set(uuid, uuid, jsonb, text, text, text);
drop function atum.work_phone_host_clear(uuid, uuid);
drop function atum.work_phone_hosts(uuid, uuid);
drop function atum.work_project_classify(uuid, jsonb, text);
drop function atum.work_project_classification_clear(uuid, uuid, uuid, text);
drop function atum.work_project_classifications_read(uuid, uuid, uuid);
drop function atum.work_phone_mint_check(uuid, uuid, uuid, text);

-- 4. Drop triggers & internal functions.
drop trigger work_phone_device_cleanup on atum_private.device_services;
drop trigger work_phone_host_env_key_changed on atum_private.work_phone_hosts;
drop trigger work_phone_company_host_override on atum_private.work_phone_company_hosts;
drop trigger work_phone_company_claim_override on atum_private.work_phone_company_claims;

drop function atum_private.work_phone_erase_principal(uuid);
drop function atum_private.work_phone_company_claim_override();
drop function atum_private.work_phone_company_host_override();
drop function atum_private.work_phone_host_env_key_changed();
drop function atum_private.work_phone_device_cleanup();
drop function atum_private.work_project_classification_json(atum_private.work_project_classifications);
drop function atum_private.work_phone_bump_classification_gen(uuid, uuid);
drop function atum_private.work_phone_lock_device(uuid, uuid);
drop function atum_private.work_phone_env_key_id(text);
drop function atum_private.work_phone_uuid_ok(text);
drop function atum_private.work_phone_iso_utc(timestamptz);

-- 5. Drop tables.
drop table atum_private.work_project_classifications;
drop table atum_private.work_phone_company_claims;
drop table atum_private.work_phone_company_hosts;
drop table atum_private.work_phone_classification_generations;
drop table atum_private.work_phone_hosts;
drop table atum_private.work_phones;

notify pgrst, 'reload schema';
commit;
