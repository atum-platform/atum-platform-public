-- Rolls back 0524. Drops sealed Work grants, the per-agent state and the Mac's event log. Each Mac re-carries its grants and the platform rebuilds
-- the entitled list from the owner's assistants on the next pull. The sequence numbers are KEPT (head_seq, applied_seq and settled_seq on
-- work_routes are 0523's columns and are not touched), so a re-apply continues above everything any Mac has seen and no sequence number is ever
-- reused under the same route identity. The CHANGE LOG is kept too (renamed work_sync_changes_kept; 0524's re-apply takes it back): a Mac whose
-- applied sequence is behind the kept head reads the changes it had not pulled, in order and without a gap, after the re-apply. Every route is left
-- closed, and 0524's re-apply holds a route that already carries sync state closed until its Mac reports it open again.
-- The kept log goes only with 0523's rollback (which refuses unless no Mac relies on its sequence numbers, or the operator discards them).
-- Refuses while 0526 is installed (its settlement reports hang off the same Mac rows): roll back 0526 first. Run with the Work route off.
begin;
set local lock_timeout='5s';
do $$ begin
  if to_regclass('atum_private.work_settlements') is not null then raise exception '0524 rollback refused: roll back 0526 first'; end if;
end $$;
drop function atum.agent_runtime_work_enrollments(text);
drop function atum.device_service_work_agent_set(uuid,jsonb);
drop function atum.device_service_work_grant_carry(uuid,jsonb,text,integer);
drop function atum.device_service_work_mac_event(uuid,jsonb);
drop function atum.device_service_work_sync_ack(uuid,jsonb);
drop function atum.device_service_work_sync_pull(uuid,jsonb);
drop trigger work_agent_unbound on atum.matrix_agents;
drop trigger work_principal_withdrawn on atum.principals;
drop trigger work_assistant_deleted on atum.assistants;
drop trigger work_assistant_withdrawn on atum.assistants;
drop trigger work_route_withdraw on atum_private.device_services;
drop function atum_private.work_agent_unbound();
drop function atum_private.work_principal_withdrawn();
drop function atum_private.work_assistant_withdrawn();
drop function atum_private.work_route_withdraw();
drop function atum_private.work_sync_delay_ms(uuid);
drop function atum_private.work_sync_refresh(uuid);
drop function atum_private.work_route_cutoff(uuid);
drop function atum_private.work_owner_withdraw(uuid);
drop function atum_private.work_agent_withdraw(uuid,uuid);
drop function atum_private.work_cutoff_agent(uuid,uuid,text);
drop function atum_private.work_next_seq(uuid);
drop function atum_private.work_agent_eligible(uuid,uuid);
drop function atum_private.work_epoch_advance(uuid,integer);
drop function atum_private.work_entitled(uuid);
drop function atum_private.work_uuid_ok(text);
drop table atum_private.work_mac_events;
drop table atum_private.work_grants;
drop table atum_private.work_agent_state;
alter table atum_private.work_sync_changes rename to work_sync_changes_kept;
update atum_private.work_routes set route_state='closed',updated_at=clock_timestamp() where route_state<>'closed';
commit;
