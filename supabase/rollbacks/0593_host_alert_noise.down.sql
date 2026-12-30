begin;
drop trigger hermes_settlement_failure_recovered on atum_private.hermes_usage_keys;
drop trigger hermes_chat_key_policy_recovered on atum_private.chat_key_policy_attestations;
drop function atum_private.hermes_billing_alert_recovered();
drop function atum.host_alert_monitor_quiet(integer),atum.host_alert_monitor_sent_grouped(text,jsonb),atum.host_alert_monitor_pending_grouped();
drop table atum_private.host_alert_code_policy;
alter table atum_private.host_alert_monitor_config drop column quiet_until,drop column grace_seconds;
commit;
