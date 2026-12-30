-- REQ-MSG-BOT-INFRA-01 Track B1 (follow-up to 0610_strangers_to_bot_and_infra_closeout.sql):
-- Validate widened hermes_usage_keys CHECK constraints in a standalone single-transaction
-- migration under SHARE UPDATE EXCLUSIVE with a bounded lock_timeout so a 55P03 retry is
-- safe and idempotent.
begin;
set local lock_timeout = '5s';
alter table atum_private.hermes_usage_keys
  validate constraint hermes_usage_keys_audience_type_check,
  validate constraint hermes_usage_scope;
commit;
