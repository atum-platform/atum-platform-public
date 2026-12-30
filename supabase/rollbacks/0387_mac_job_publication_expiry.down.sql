begin;
set local lock_timeout='10s';

drop trigger mac_job_publication_outcome_sync on atum_private.cloud_occurrences;
drop function atum_private.mac_job_publication_outcome_sync();
drop function atum_private.mac_job_publication_expire(integer);
drop function atum.cloud_admission_expire(integer);
alter function atum.cloud_admission_expire_pre_0387(integer) rename to cloud_admission_expire;
revoke all on function atum.cloud_admission_expire(integer)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_admission_expire(integer) to service_role;

commit;
