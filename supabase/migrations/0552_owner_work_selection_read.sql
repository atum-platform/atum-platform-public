begin;

-- The native picker reads the same row and revision the selection write fences.
-- This owner read requires no Mac enrollment or Work gate announcement.
create function atum.device_service_work_selection_read(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare snapshot jsonb;
begin
  perform atum_private.matrix_model_owned_agent(p_owner,p_agent);
  select jsonb_build_object('revision',revision,'selection',work_selection) into snapshot
    from atum_private.matrix_model_choices where owner=p_owner and agent=p_agent;
  return coalesce(snapshot,jsonb_build_object('revision',0,'selection',null));
end $$;

revoke all on function atum.device_service_work_selection_read(uuid,uuid)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.device_service_work_selection_read(uuid,uuid) to service_role;

commit;
