\set ON_ERROR_STOP on
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- 0529 rollback and re-apply (the plan fact and the consent record). The rollback drops only what 0529 added: the consent reads off again
-- (default off, the fail-safe direction) and the 0523/0524 sync keeps answering a 1.1 pull exactly as before.

select set_config('r.owner',atum.matrix_resolve_principal('https://work.test','O-WSUB-RB')->>'principal',true);
select set_config('r.dev','e5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b9d',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,
  matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('r.dev')::uuid,current_setting('r.owner')::uuid,'MacBook Pro','26.6.2',k,atum_private.key_id(k),k,atum_private.key_id(k),'@r:work.test','WSUBRB',
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['fixture'],'active'
from (select atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg') k) v;
select atum.device_service_work_enroll(current_setting('r.owner')::uuid,jsonb_build_object('operation','work_enroll','deviceServiceId',current_setting('r.dev'),
  'socketPath','/Users/nm/.atum/w/0123456789ab/g','gateId',jsonb_build_object('deviceServiceId',current_setting('r.dev'),'accountId',current_setting('r.owner')::uuid,'routeEpoch',1)));
select atum.device_service_work_subscription_report(current_setting('r.owner')::uuid,jsonb_build_object('operation','work_subscription_report','deviceServiceId',current_setting('r.dev'),
  'accountId',current_setting('r.owner'),'routeEpoch',1,'provider','codex','state','connected','observedAt',floor(extract(epoch from clock_timestamp())*1000)::bigint));
select is((select count(*)::int from atum_private.work_subscription_facts),1,'before: a fact is recorded');

\i :down0529
select ok(to_regprocedure('atum.device_service_work_subscription_report(uuid,jsonb)') is null and to_regprocedure('atum.device_service_work_consent_set(uuid,jsonb)') is null
  and to_regprocedure('atum.device_service_work_consent_revoke(uuid,jsonb)') is null and to_regprocedure('atum.device_service_work_subscription_state(uuid,jsonb)') is null
  and to_regprocedure('atum.device_service_work_sync_pull_12(uuid,jsonb)') is null and to_regprocedure('atum.device_service_work_sync_ack_12(uuid,jsonb)') is null
  and to_regprocedure('atum.agent_runtime_work_subscriptions(text)') is null and to_regprocedure('atum_private.work_consent_snapshot(uuid,uuid)') is null
  and to_regprocedure('atum_private.work_consent_covers(uuid,uuid,uuid)') is null,'the rollback drops every function 0529 made');
select is((select count(*)::int from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='atum_private' and c.relname in ('work_subscription_facts','work_consents','work_consent_events','work_consent_delivery')),0,'and the four tables');
select is(atum.device_service_work_sync_pull(current_setting('r.owner')::uuid,jsonb_build_object('operation','work_sync_pull','deviceServiceId',current_setting('r.dev'),
  'accountId',current_setting('r.owner'),'appliedSeq',0,'routeEpoch',1))->>'headSeq','0','the 0524 pull still answers (the rollback touched no 0523/0524 function)');
select ok(to_regprocedure('atum.device_service_work_sync_ack(uuid,jsonb)') is not null and to_regprocedure('atum.agent_runtime_work_enrollments(text)') is not null,'... and so do the ack and the enrollment read');

\i :up0529
select ok(to_regprocedure('atum.device_service_work_consent_set(uuid,jsonb)') is not null and to_regprocedure('atum.agent_runtime_work_subscriptions(text)') is not null,'applying 0529 again restores the functions');
select is(atum_private.work_consent_record(current_setting('r.owner')::uuid)->>'state','off','with the consent default off');
select is((select count(*)::int from atum_private.work_subscription_facts),0,'and no fact (the Mac re-reports it)');
select is(atum_private.work_subscription_status(current_setting('r.dev')::uuid),null,'which reads as absent, never as connected');
select * from finish();
rollback;
