-- Rolls back 0523 (and requires 0524 to be rolled back first). Discards only Work facts: the Mac reports them again.
-- It never touches device_services, a Mac route or any account data. Refuses while 0524's tables exist, and while any Mac has sync sequence numbers (see below).
begin;
set local lock_timeout='5s';
do $$ begin
  if to_regclass('atum_private.work_grants') is not null then raise exception '0523 rollback refused: roll back 0524 first'; end if;
  -- work_routes holds each Mac's sync sequence numbers (head, applied, settled). Dropping it would let a re-apply issue the same
  -- numbers again under the same device identity, which a Mac that remembers them would read as new changes. Refuse unless the
  -- operator states that no Mac relies on them: set atum.work_route_discard_sync_sequences='on' for this transaction.
  if exists(select 1 from atum_private.work_routes where head_seq>0 or applied_seq>0)
    and coalesce(current_setting('atum.work_route_discard_sync_sequences',true),'off')<>'on' then
    raise exception '0523 rollback refused: a Mac has sync sequence numbers; these would restart (set atum.work_route_discard_sync_sequences=on to discard them)';
  end if;
end $$;
drop function atum.device_service_work_facts_list(uuid);
drop function atum.device_service_work_enroll(uuid,jsonb);
drop function atum.work_route_provision(uuid,text);
drop function atum.work_route_configure(text,text[],integer);
drop function atum_private.work_facts(uuid);
drop function atum_private.work_route_host(uuid);
-- the change log 0524's rollback kept belongs to these sequence numbers: it goes with them (this point is reached only with none to keep, or on the operator's word)
drop table if exists atum_private.work_sync_changes_kept;
drop table atum_private.work_routes;
drop table atum_private.work_route_settings;
drop function atum_private.work_client_ids_valid(text[]);
commit;
