-- Quiesce enrollment and publication first. Never remove pins to force a down.
begin;
set local lock_timeout = '5s';
lock table atum_private.personal_mac_registrations,atum_private.personal_mac_turns,
  atum_private.agent_home_publication_publishers in access exclusive mode;
do $$ begin
  if exists(select from atum_private.personal_mac_registrations) then raise exception 'personal_registrations_retained'; end if;
  if exists(select from atum_private.personal_mac_turns) then raise exception 'personal_receipts_retained'; end if;
  if exists(select from atum_private.agent_home_publication_publishers where session_id is not null)
    then raise exception 'publisher_sessions_retained'; end if;
end $$;
drop trigger personal_mac_executor_insert on atum.matrix_executors;
drop trigger personal_mac_executor_transition on atum.matrix_executors;
drop trigger personal_mac_publisher_cleared on atum_private.agent_home_publication_publishers;
drop function atum_private.personal_mac_executor_guard(),atum_private.personal_mac_publisher_cleared(),
  atum_private.personal_mac_lock(uuid,uuid),atum_private.personal_mac_pins(uuid,uuid,uuid,uuid,text,text),
  atum_private.personal_mac_enroll(uuid,uuid,uuid,uuid,text),atum_private.personal_mac_initialize(uuid,uuid,uuid,uuid,text),
  atum_private.personal_mac_renew(uuid,uuid,uuid,uuid,text),atum_private.personal_mac_finish(uuid,uuid,uuid,text,timestamptz),
  atum_private.personal_mac_withdraw(uuid,uuid,uuid),atum_private.personal_mac_authority(uuid,uuid,text),
  atum_private.personal_mac_publication_valid(uuid,uuid,uuid,text,boolean,uuid,text,uuid,text),
  atum_private.personal_mac_publisher(uuid,uuid,uuid,text,text,uuid),
  atum_private.personal_mac_publication_current(uuid,text,uuid,uuid,text,text),
  atum_private.personal_mac_publication_lease(uuid,text,uuid,integer,uuid,text,text),
  atum.agent_home_publication_lease(uuid,text,uuid,integer);
alter function atum_private.agent_home_publication_lease_pre_0686(uuid,text,uuid,integer)
  rename to agent_home_publication_lease;
alter function atum_private.agent_home_publication_lease(uuid,text,uuid,integer) set schema atum;
grant execute on function atum.agent_home_publication_lease(uuid,text,uuid,integer) to service_role;
alter function atum_private.personal_mac_authority_pre_0686(uuid,uuid,text) rename to personal_mac_authority;
drop table atum_private.personal_mac_registrations;
commit;
