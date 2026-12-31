-- Quiesce before rollback. Keep the guard over any existing personal receipts.
begin;
set local lock_timeout = '5s';
lock table atum_private.personal_mac_turns in access exclusive mode;
do $$ begin
  if exists(select from atum_private.personal_mac_turns) then raise exception 'personal_receipts_retained'; end if;
end $$;
drop trigger personal_mac_close_send on atum_private.personal_mac_turns;
drop function atum_private.personal_mac_close_send();
drop function atum.agent_home_publication_lease(uuid,text,uuid,integer),
  atum_private.personal_mac_start_send(uuid,uuid,jsonb,text);
alter function atum_private.agent_home_publication_lease_pre_0685(uuid,text,uuid,integer)
  rename to agent_home_publication_lease;
alter function atum_private.agent_home_publication_lease(uuid,text,uuid,integer) set schema atum;
grant execute on function atum.agent_home_publication_lease(uuid,text,uuid,integer) to service_role;
drop index atum_private.personal_mac_turns_executor;
alter table atum_private.personal_mac_turns drop column wire_sha256;
commit;
