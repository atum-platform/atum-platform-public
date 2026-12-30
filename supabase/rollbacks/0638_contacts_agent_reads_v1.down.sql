-- Rollback for 0638_contacts_agent_reads_v1.sql (REQ-CONTACT-MANAGEMENT-01 Wave P2 + Read C/D).
-- Verifies exact 0638 wrapper presence, restores atum.cloud_controller_agent from
-- atum_private.cloud_controller_agent_pre_0638 with service_role-only grants, and drops
-- 0638's Read A/B/C/D helpers and shared private cores.
begin;
set local lock_timeout = '5s';

do $$
declare
  v_wrapper text;
begin
  if to_regprocedure('atum_private.cloud_controller_agent_pre_0638(uuid,text,uuid,jsonb)') is null
     or to_regprocedure('atum.cloud_controller_agent(uuid,text,uuid,jsonb)') is null then
    raise exception '0638 rollback refused: cloud_controller_agent predecessor missing';
  end if;
  v_wrapper := pg_get_functiondef('atum.cloud_controller_agent(uuid,text,uuid,jsonb)'::regprocedure);
  if position('atum_private.cloud_controller_agent_contact_facts' in v_wrapper) = 0
     or position('atum_private.cloud_controller_agent_pre_0638' in v_wrapper) = 0 then
    raise exception '0638 rollback refused: cloud_controller_agent wrapper drift';
  end if;
end $$;

drop function atum.cloud_controller_agent(uuid, text, uuid, jsonb);
alter function atum_private.cloud_controller_agent_pre_0638(uuid, text, uuid, jsonb)
  rename to cloud_controller_agent;
alter function atum_private.cloud_controller_agent(uuid, text, uuid, jsonb)
  set schema atum;

revoke all on function atum.cloud_controller_agent(uuid, text, uuid, jsonb)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
grant execute on function atum.cloud_controller_agent(uuid, text, uuid, jsonb)
  to service_role;

drop function atum.s2_company_channel_people(text, text, text, jsonb);
drop function atum.company_ai_channel_roster_v2(uuid, text, uuid, jsonb);
drop function atum.agent_runtime_host_contacts(text);

drop function atum_private.cloud_controller_agent_contact_facts(uuid, text, uuid, jsonb);
drop function atum_private.company_channel_people_v2(uuid, uuid);
drop function atum_private.contact_facts(uuid);

notify pgrst, 'reload schema';
commit;
