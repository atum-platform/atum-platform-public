-- Rollback 0669: remove atum.work_mobile_sync_hosts(uuid, uuid).
begin;
set local lock_timeout = '5s';

drop function if exists atum.work_mobile_sync_hosts(uuid, uuid);

commit;
