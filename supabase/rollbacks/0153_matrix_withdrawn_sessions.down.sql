-- Rollback of 0153 (Matrix withdrawn sessions), run once with psql -1.
--
-- Drops the two triggers and their functions. Executors 0153 fenced stay revoking and
-- leases it released stay released: a withdrawn session is never revived by a rollback,
-- and a restored principal enrolls new executors either way. Afterwards suspension again
-- needs the runbook's manual drain, and a withdrawn executor's lease lapses on its own.
drop trigger if exists principals_suspend_matrix_executors on atum.principals;
drop trigger if exists matrix_executor_withdrawn_lease on atum.matrix_executors;
drop function if exists atum_private.fence_suspended_principal_executors();
drop function if exists atum_private.release_withdrawn_executor_lease();
