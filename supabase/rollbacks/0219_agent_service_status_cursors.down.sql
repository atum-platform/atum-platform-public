begin;

-- Source rollback must accompany this database rollback: restore 0179's invariant pin from
-- atum_private.cloud_controller_lease_inner back to atum.cloud_controller_lease in the same change.
drop function if exists atum.cloud_controller_room_cursors(uuid,text,uuid,jsonb);
drop function if exists atum.agent_service_status(uuid,uuid);
drop function if exists atum_private.cloud_presence_deadline(uuid);
drop function if exists atum_private.cloud_presence_record(uuid,uuid,text,text);
do $$
begin
  -- Guard the swap as one unit. A repeated rollback must not drop the already-restored
  -- 0214 entry point merely because the 0219 wrapper has the same public signature.
  if to_regprocedure('atum_private.cloud_controller_lease_inner(uuid,jsonb)') is not null then
    drop function atum.cloud_controller_lease(uuid,jsonb);
    alter function atum_private.cloud_controller_lease_inner(uuid,jsonb) set schema atum;
    alter function atum.cloud_controller_lease_inner(uuid,jsonb) rename to cloud_controller_lease;
  end if;
end $$;
revoke all on function atum.cloud_controller_lease(uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.cloud_controller_lease(uuid,jsonb) to service_role;

drop table if exists atum_private.cloud_room_cursors;
drop table if exists atum_private.cloud_presence;

commit;
