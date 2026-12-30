-- Standalone billing dependency for installations where account deletion is held.
-- Keep the owner lock and authorization grants identical in both migration orders.
begin;
set local lock_timeout='10s';

create or replace function atum_private.hermes_runtime_enrollment_allowed(p_owner uuid,p_agent uuid,p_purpose text)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform 1 from atum.principals where id=p_owner and state not in ('deleting','deleted') for share;
 if not found then return false;end if;
 return exists(select 1 from atum_private.agent_runtime r
   where (r.agent=p_agent or p_purpose='video') and r.owner=p_owner
    and r.runtime='hermes' and r.state='active');
end $$;
revoke all on function atum_private.hermes_runtime_enrollment_allowed(uuid,uuid,text)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum_private.hermes_runtime_enrollment_allowed(uuid,uuid,text) to service_role;
do $billing$
begin
 if exists(select 1 from pg_roles where rolname='atum_gateway_billing') then
   grant execute on function atum_private.hermes_runtime_enrollment_allowed(uuid,uuid,text) to atum_gateway_billing;
 end if;
end $billing$;

commit;
