-- Rollback of 0177_human_matrix_users.sql. Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0177_human_matrix_users.down.sql
-- It removes the recorded IDs, their three functions, and the two owner-bound directory
-- reads with their limit. 0177 changed no existing function, so 0154's alias_check and
-- alias_lookup are untouched (a person's handle resolves there with "matrixUser": null).
-- Roll the shell back first: a shell that reads through alias_directory_check and
-- alias_directory_lookup answers those requests with 503 once they are gone. Nothing else
-- depends on them. Every recorded ID is a copy of what MAS holds, so re-applying 0177 and
-- running the backfill restores them; leftover directory counters in atum.rate_limits
-- expire within a day.

drop function atum.alias_directory_lookup(uuid, text);
drop function atum.alias_directory_check(uuid, text, text);
drop function atum_private.alias_directory_bound(uuid, text);
drop function atum.matrix_human_users_pending(text, uuid, int);
drop function atum.matrix_human_user_record(uuid, text, text, text);
drop function atum.matrix_human_user_recorded(uuid);
drop table atum_private.human_matrix_users;
