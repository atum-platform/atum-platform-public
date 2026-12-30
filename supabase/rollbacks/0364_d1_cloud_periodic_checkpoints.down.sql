-- Roll back only the 0364 callable surface. Already committed generations remain
-- valid lineage and are intentionally not rewritten or deleted.
begin;
set local lock_timeout='10s';

drop function if exists
  atum.agent_home_cloud_checkpoint_reserve(uuid,uuid,jsonb,boolean),
  atum.agent_home_cloud_checkpoint_archive_upload_begin(uuid,uuid,uuid,bigint,bigint),
  atum.agent_home_cloud_checkpoint_archive_upload_check(uuid,uuid,uuid,bigint,uuid,bigint),
  atum.agent_home_cloud_checkpoint_archive_upload_complete(uuid,uuid,uuid,bigint,uuid,bigint,text),
  atum.agent_home_cloud_periodic_checkpoint_commit(uuid,uuid,uuid,jsonb,jsonb,boolean),
  atum.agent_home_cloud_standing(uuid,text,uuid);

commit;
