-- Coordinator-only read-only inventory. Object evidence, not migration-number guesses.
begin isolation level repeatable read read only;
select jsonb_build_object(
 'privateErasureIntents',to_regclass('atum_private.company_private_cos_erasure_intents') is not null,
 'cosProfiles',exists(select 1 from pg_attribute where attrelid=to_regclass('atum_private.company_ai_agents') and attname='profile_revision' and not attisdropped),
 'appleTransactions',to_regclass('atum_private.apple_transactions') is not null,
 'applePaidSource',exists(select 1 from ledger.system_accounts where name='topup_apple'),
 'appleTopup',to_regprocedure('ledger.topup_apple(uuid,bigint,text,text)') is not null,
 'appleSandboxAllowlist',to_regclass('atum_private.apple_sandbox_allowlist') is not null,
 'appleSandboxGrant',to_regprocedure('ledger.grant_apple_sandbox(uuid,bigint,text,text)') is not null,
 'appleSandboxSource',exists(select 1 from ledger.system_accounts where name='topup_apple_sandbox'),
 'ownerLanguages',to_regclass('atum_private.owner_languages') is not null,
 'ownerLanguageErase',to_regprocedure('atum.owner_language_erase(uuid)') is not null,
 'nativeCompanyAudiences',to_regclass('atum_private.company_agent_audiences') is not null);
do $$ declare history jsonb; begin
 if to_regclass('supabase_migrations.schema_migrations') is null then
   raise notice 'Migration history table absent; no applied-history conclusion';
 else
   execute $q$select jsonb_agg(jsonb_build_object('version',version,'name',to_jsonb(h)->>'name',
     'history_kind',case when version ~ '^[0-9]{4}$' then 'sequential' else 'timestamp_or_other' end)
     order by length(version),version) from supabase_migrations.schema_migrations h$q$ into history;
   raise notice 'Applied history: %',history;
 end if;
end $$;
commit;
