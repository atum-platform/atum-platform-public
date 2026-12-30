-- Rollback of 0529 (Work subscriptions: the plan fact and the consent record).
-- Everything 0529 added is dropped. That is the fail-safe direction: with no consent record every plan question answers NO (default off),
-- and the Mac, which reads only through contract 1.2, simply gets pages without a snapshot and refuses plan launches as stale. What the
-- owner granted is lost and is granted again (it is an explicit act); the plan facts are re-reported by the Macs within an hour.
-- Nothing of 0523/0524/0526/0528 is touched: 0529 replaced none of their functions.
begin;
set local lock_timeout='5s';
drop function if exists atum.agent_runtime_work_subscriptions(text);
drop function if exists atum.device_service_work_sync_ack_12(uuid,jsonb);
drop function if exists atum.device_service_work_sync_pull_12(uuid,jsonb);
drop function if exists atum.device_service_work_subscription_state(uuid,jsonb);
drop function if exists atum.device_service_work_consent_revoke(uuid,jsonb);
drop function if exists atum.device_service_work_consent_set(uuid,jsonb);
drop function if exists atum.device_service_work_subscription_report(uuid,jsonb);
drop function if exists atum_private.work_consent_snapshot(uuid,uuid);
drop function if exists atum_private.work_consent_covers(uuid,uuid,uuid);
drop function if exists atum_private.work_subscription_status(uuid);
drop function if exists atum_private.work_consent_record(uuid);
drop table if exists atum_private.work_consent_delivery;
drop table if exists atum_private.work_consent_events;
drop table if exists atum_private.work_consents;
drop table if exists atum_private.work_subscription_facts;
drop function if exists atum_private.work_uuid_set_ok(uuid[],integer,integer);
commit;
