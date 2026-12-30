-- Loss-averse rollback for T1 convergence. Old provider effects and historical
-- bindings are retained for forward reconciliation; removed dual-service
-- authority is never silently reopened.
begin;
revoke all on atum_private.team_space_legacy_service_records
  from public,anon,authenticated,service_role,ledger_service;
commit;
