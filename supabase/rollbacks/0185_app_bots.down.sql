-- Disable the host and routes before this rollback.  Reconcile durable unknown
-- outcomes first: this removes the app-bot journal and consent records.
begin;
do $$ declare f regprocedure; begin
  for f in select p.oid::regprocedure from pg_proc p
    where p.pronamespace in ('atum'::regnamespace,'atum_private'::regnamespace)
      and p.proname like 'app_bot_%'
  loop execute format('drop function %s cascade', f); end loop;
end $$;
drop table atum_private.app_bot_turn_attempts;
drop table atum_private.app_bot_turns;
drop table atum_private.app_bot_consents;
drop table atum_private.app_bot_devices;
drop table atum_private.app_bots;
drop table atum_private.app_bot_host_credentials;
drop table atum_private.app_bot_hosts;
delete from atum.principals p where p.id in ('00000000-0000-4000-8000-00000000b002','00000000-0000-4000-8000-00000000b003')
  and not exists (select 1 from atum.principal_identities i where i.principal=p.id);
commit;
