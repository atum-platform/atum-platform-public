-- REQ-PETS-TO-WORK-01 Slice P1 (follow-up to 0608_work_pet.sql):
-- Validate account_preferences_matrix_scope in its own single-transaction migration
-- under SHARE UPDATE EXCLUSIVE with a bounded lock_timeout so a 55P03 retry is safe
-- and idempotent.
begin;
set local lock_timeout = '5s';
alter table atum_private.account_preferences
  validate constraint account_preferences_matrix_scope;
commit;
