-- Removing the RPC does not revert runtime epochs or images / discard intake.
-- Restores the 0466 stop body (receipt stripped), the version 0488 replaced.
begin;
drop function atum.host_bridge_upgrade(uuid,uuid,text,uuid,uuid,bigint,text);
create or replace function atum.host_bridge_stop(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid,p_generation bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb;
begin
 perform atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 perform pg_advisory_xact_lock(hashtextextended('atum.host-start:'||p_agent::text,0));
 update atum_private.agent_runtime set desired='stopped',updated_at=clock_timestamp()
 where agent=p_agent and owner=p_owner and computer=p_computer and incarnation=p_incarnation and generation=p_generation returning (to_jsonb(agent_runtime.*)-'ratelimit_override_receipt') into r;
 if r is null then raise exception 'runtime_stale' using errcode='55000'; end if;
 return r;
end $$;
drop table atum_private.host_upgrade_stops;
commit;
