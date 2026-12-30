-- Roll callers/controller/desktop back first. This down migration refuses while any sweep work,
-- opt-out, receipt, finding, authorization or non-default policy remains; billing/publication
-- evidence is never erased to make rollback fit.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.agent_sweep_state') is null then
    raise exception '0316 rollback refused: migration is not applied'; end if;
  if exists(select 1 from atum_private.cloud_occurrences where kind='followup_sweep')
    or exists(select 1 from atum_private.agent_sweep_state where not enabled or settings_revision<>1
      or active_occurrence is not null or silent_streak<>0 or source_digest is not null
      or budget_day is not null or checks_held<>0 or checks_used<>0 or models_held<>0 or models_used<>0
      or offers_held<>0 or offers_used<>0 or model_micro_protons_held<>0 or model_micro_protons_used<>0)
    or exists(select 1 from atum_private.agent_sweep_findings)
    or exists(select 1 from atum_private.agent_sweep_setting_requests)
    or exists(select 1 from atum_private.agent_sweep_native_requests)
    or exists(select 1 from atum_private.agent_sweep_native_authorizations)
    or exists(select 1 from atum_private.agent_sweep_policy where mode<>'off')
    or exists(select 1 from atum_private.cloud_model_grants where task_kind='followup_sweep')
  then raise exception '0316 rollback refused: retained sweep state or receipts exist'; end if;
end
$guard$;

drop trigger if exists native_sweep_publication_receipt on atum_private.agent_home_publication_outbox;
drop trigger if exists cloud_sweep_publication_receipt on atum_private.cloud_agent_outbox;
drop trigger if exists hold_native_sweep_publication on atum_private.agent_home_publication_outbox;
drop trigger if exists owner_time_zone_sweep_reschedule on atum_private.owner_time_zones;
drop trigger if exists assistant_sweep_lifecycle on atum.assistants;

drop function if exists atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb);
drop function if exists atum.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean);
drop function if exists atum.matrix_agent_sweep_setting_read(uuid,uuid);
drop function if exists atum.matrix_agent_sweep_setting_mutate(uuid,uuid,jsonb);
drop function if exists atum.agent_sweep_policy_set(text,uuid,timestamptz);
drop function if exists atum.agent_sweep_erase(uuid,uuid);
drop function if exists atum.agent_sweep_pending_publications(integer);
drop function if exists atum.agent_sweep_native_publication_stage_allowed(uuid,uuid,uuid);

drop function atum.agent_home_publication_claim(text,integer,integer);
alter function atum_private.agent_home_publication_claim_pre_0316(text,integer,integer)
  rename to agent_home_publication_claim;
alter function atum_private.agent_home_publication_claim(text,integer,integer) set schema atum;

drop function atum.agent_home_publication_claim_one(uuid,text,integer);
alter function atum_private.agent_home_publication_claim_one_pre_0316(uuid,text,integer)
  rename to agent_home_publication_claim_one;
alter function atum_private.agent_home_publication_claim_one(uuid,text,integer) set schema atum;

drop function atum.cloud_controller_agent(uuid,text,uuid,jsonb);
alter function atum_private.cloud_controller_agent_pre_0316(uuid,text,uuid,jsonb)
  rename to cloud_controller_agent;
alter function atum_private.cloud_controller_agent(uuid,text,uuid,jsonb) set schema atum;

drop function atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean);
alter function atum_private.agent_home_authority_admit_pre_0316(uuid,uuid,text,jsonb,text,boolean)
  rename to agent_home_authority_admit;
alter function atum_private.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean) set schema atum;

drop function atum.cloud_model_grant_check(text,uuid,text);
alter function atum_private.cloud_model_grant_check_pre_0316(text,uuid,text)
  rename to cloud_model_grant_check;
alter function atum_private.cloud_model_grant_check(text,uuid,text) set schema atum;

drop function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb);
alter function atum_private.cloud_controller_occurrence_pre_0316(uuid,text,uuid,jsonb)
  rename to cloud_controller_occurrence;
alter function atum_private.cloud_controller_occurrence(uuid,text,uuid,jsonb) set schema atum;

drop function atum.cloud_controller_agent_routine_inventory(uuid,uuid,text,jsonb);
alter function atum_private.cloud_controller_agent_routine_inventory_pre_0316(uuid,uuid,text,jsonb)
  rename to cloud_controller_agent_routine_inventory;
alter function atum_private.cloud_controller_agent_routine_inventory(uuid,uuid,text,jsonb) set schema atum;

drop function if exists atum_private.agent_sweep_publication_receipt();
drop function if exists atum_private.agent_sweep_hold_native_publication();
drop function if exists atum_private.agent_sweep_expire_pending();
drop function if exists atum_private.agent_sweep_cloud_outbox_stage(uuid,text,uuid,jsonb);
drop function if exists atum_private.agent_sweep_settle(uuid,uuid,text,jsonb);
drop function if exists atum_private.agent_sweep_settle_valid(jsonb);
drop function if exists atum_private.agent_sweep_native_dispatch(uuid,uuid,jsonb,text,boolean);
drop function if exists atum_private.agent_sweep_native_home_admit(uuid,uuid,jsonb,jsonb,text,boolean);
drop function if exists atum_private.agent_sweep_cloud_dispatch(uuid,text,uuid,jsonb);
drop function if exists atum_private.agent_sweep_cancel_claim(uuid,text,timestamptz);
drop function if exists atum_private.agent_sweep_claim(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean);
drop function if exists atum_private.agent_sweep_recover_expired(uuid);
drop function if exists atum_private.agent_sweep_roll_budget_day(atum_private.agent_sweep_state,text,timestamptz);
drop function if exists atum_private.agent_sweep_defer(text,timestamptz);
drop function if exists atum_private.agent_sweep_activity_valid(jsonb);
drop function if exists atum_private.agent_sweep_zone_changed();
drop function if exists atum_private.agent_sweep_assistant_lifecycle();
drop function if exists atum_private.agent_sweep_suppress_offer(uuid,text);
drop function if exists atum_private.agent_sweep_ensure(uuid,uuid);
drop function if exists atum_private.agent_sweep_policy_json(atum_private.agent_sweep_policy);
drop function if exists atum_private.agent_sweep_setting_json(atum_private.agent_sweep_state);
drop function if exists atum_private.agent_sweep_next_boundary(uuid,timestamptz);

drop table atum_private.agent_sweep_native_authorizations;
drop table atum_private.agent_sweep_native_requests;
drop table atum_private.agent_sweep_setting_requests;
drop table atum_private.agent_sweep_findings;
drop table atum_private.agent_sweep_state;
drop table atum_private.agent_sweep_policy;

alter table atum_private.cloud_model_grants drop column task_kind;

drop index atum_private.cloud_occurrences_sweep_claim_request;
drop index atum_private.cloud_occurrences_live_sweep_per_agent;
alter table atum_private.cloud_occurrences
  drop constraint cloud_occurrences_delivery_record_check,
  add constraint cloud_occurrences_delivery_record_check check (
    (delivery_disposition is null and delivery_queue_seq is null and delivery_home_generation is null)
    or (delivery_disposition is not null and delivery_queue_seq is not null and delivery_home_generation is not null
      and state='completed' and transaction_id is not null
      and (delivery_disposition<>'silent' or (outcome='answered' and published_event is null)))
  ),
  drop constraint cloud_occurrences_owner_agent_id_key,
  drop constraint cloud_occurrences_sweep_result_check,
  drop constraint cloud_occurrences_sweep_finding_hashes_check,
  drop constraint cloud_occurrences_sweep_source_status_check,
  drop constraint cloud_occurrences_sweep_body_sha256_check,
  drop constraint cloud_occurrences_sweep_source_digest_check,
  drop constraint cloud_occurrences_sweep_terminal_disposition_check,
  drop constraint cloud_occurrences_sweep_requested_disposition_check,
  drop constraint cloud_occurrences_sweep_settlement_hash_check,
  drop constraint cloud_occurrences_sweep_result_fingerprint_check,
  drop constraint cloud_occurrences_sweep_model_hold_check,
  drop constraint cloud_occurrences_sweep_funding_lane_check,
  drop constraint cloud_occurrences_sweep_claim_owner_event_at_check,
  drop constraint cloud_occurrences_sweep_claim_owner_event_check,
  drop constraint cloud_occurrences_sweep_claim_fingerprint_check,
  drop constraint cloud_occurrences_sweep_policy_version_check,
  drop constraint cloud_occurrences_sweep_settings_revision_check,
  drop constraint cloud_occurrences_scheduled_namespace_check,
  drop constraint cloud_occurrences_sweep_identity_check,
  drop constraint cloud_occurrences_execution_home_check,
  drop constraint cloud_occurrences_kind_check,
  drop column sweep_settlement_result,
  drop column sweep_receipt_id,
  drop column sweep_body_sha256,
  drop column sweep_outbox_id,
  drop column sweep_finding_hashes,
  drop column sweep_source_status,
  drop column sweep_source_digest,
  drop column sweep_terminal_disposition,
  drop column sweep_requested_disposition,
  drop column sweep_settlement_request_hash,
  drop column sweep_result_fingerprint,
  drop column sweep_authority,
  drop column sweep_model_hold_micro_protons,
  drop column sweep_funding_lane,
  drop column sweep_claim_owner_event_at_ms,
  drop column sweep_claim_owner_event,
  drop column sweep_claim_fingerprint,
  drop column sweep_claim_request,
  drop column sweep_policy_version,
  drop column sweep_settings_revision,
  drop column execution_home,
  drop column kind;

alter table atum.assistants drop constraint assistants_sweep_identity_key;

revoke all on function atum.cloud_controller_agent(uuid,text,uuid,jsonb),
  atum.agent_home_publication_claim(text,integer,integer),
  atum.agent_home_publication_claim_one(uuid,text,integer),
  atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean),
  atum.cloud_model_grant_check(text,uuid,text),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb),
  atum.cloud_controller_agent_routine_inventory(uuid,uuid,text,jsonb)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_agent(uuid,text,uuid,jsonb),
  atum.agent_home_publication_claim(text,integer,integer),
  atum.agent_home_publication_claim_one(uuid,text,integer),
  atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb),
  atum.cloud_controller_agent_routine_inventory(uuid,uuid,text,jsonb)
  to service_role;
grant execute on function atum.cloud_model_grant_check(text,uuid,text) to ledger_service;

commit;
