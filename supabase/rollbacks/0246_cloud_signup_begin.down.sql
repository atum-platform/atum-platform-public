-- 0246 rollback: drop atum.cloud_signup_begin and atum.cloud_signup_eligible. They own no state; the lifecycle rows it created for default
-- agents stay in atum_private.mobile_agent_lifecycle_requests (they bind rooms the controller made; 0233's own
-- rollback refuses while any row exists, so they are never orphaned). A repeated rollback is a no-op.
-- Forward migration: supabase/migrations/0246_cloud_signup_begin.sql.
begin;
drop function if exists atum.cloud_signup_begin(uuid,uuid,integer,uuid);
drop function if exists atum.cloud_signup_eligible(uuid,uuid);
commit;
