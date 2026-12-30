-- Rollback of 0187_account_verification.sql. Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0187_account_verification.down.sql
-- Roll the shell back first, or set ATUM_MATRIX_OFFICIAL_ACCOUNTS_ENABLED=false and redeploy:
-- a shell that serves GET /api/matrix/v1/official-accounts answers it 503 once
-- atum.official_accounts is gone, which desktops treat as unavailable (no marks, no Founder
-- chat creation). Nothing else depends on these objects.
-- It drops the four functions and both tables, so the recorded tiers, the founder role and
-- their audit go with them. Note them first to record them again after re-applying 0187:
--   select v.tier, v.role, u.matrix_user from atum_private.account_verifications v
--     join atum_private.human_matrix_users u using (principal);
-- 0154's alias directory is untouched: the Founder keeps the handle founder (release it there
-- with alias_operator_quarantine and alias_operator_release if that is the intent). Leftover
-- official-accounts counters in atum.rate_limits expire within a day.

drop function atum.official_accounts(uuid);
drop function atum.account_verification_plan(text, text);
drop function atum.account_verification_clear(text, text, text, uuid);
drop function atum.account_verification_set(text, text, text, text, text, uuid);
drop function atum_private.account_verification_next_generation(uuid);
drop function atum_private.account_verification_replay(text, uuid, text, uuid, text, text);
drop function atum_private.account_verification_principal_lock(uuid);
drop function atum_private.account_verification_request_lock(text, uuid);
drop function atum_private.account_verification_person(text);
drop function atum_private.account_verification_valid(text, text, text, uuid);
drop table atum_private.account_verification_events;
drop table atum_private.account_verifications;
drop function atum_private.account_verification_guard();
