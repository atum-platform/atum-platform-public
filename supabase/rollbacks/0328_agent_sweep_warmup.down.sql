-- Operational rollback for 0328. Roll callers back first. Durable nudge occurrences are receipts,
-- so this refuses rather than deleting or reclassifying one.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if not exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='agent_sweep_state' and column_name='warmup_anchor_at')
  then raise exception '0328 rollback refused: 0328 is not applied'; end if;
  if exists(select 1 from atum_private.cloud_occurrences where kind='warmup_nudge')
  then raise exception '0328 rollback refused: retain warmup occurrence receipts'; end if;
end
$guard$;

drop trigger if exists assistant_sweep_warmup_lifecycle on atum.assistants;
drop trigger if exists assistant_sweep_00_warmup_retire on atum.assistants;
drop trigger if exists owner_time_zone_sweep_warmup_reschedule on atum_private.owner_time_zones;
drop trigger if exists agent_sweep_occurrence_profile on atum_private.cloud_occurrences;
drop trigger if exists hold_native_warmup_publication on atum_private.agent_home_publication_outbox;
drop trigger if exists cloud_warmup_publication_receipt on atum_private.cloud_agent_outbox;
drop trigger if exists native_warmup_publication_receipt on atum_private.agent_home_publication_outbox;
drop trigger if exists agent_sweep_warmup_setting_change on atum_private.agent_sweep_state;

drop function atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb);
alter function atum_private.cloud_controller_agent_sweep_pre_0328(uuid,text,uuid,jsonb)
  rename to cloud_controller_agent_sweep;
alter function atum_private.cloud_controller_agent_sweep(uuid,text,uuid,jsonb) set schema atum;

drop function atum.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean);
alter function atum_private.matrix_agent_sweep_executor_pre_0328(uuid,uuid,jsonb,text,boolean)
  rename to matrix_agent_sweep_executor;
alter function atum_private.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean) set schema atum;

drop function atum.agent_sweep_erase(uuid,uuid);
alter function atum_private.agent_sweep_erase_pre_0328(uuid,uuid) rename to agent_sweep_erase;
alter function atum_private.agent_sweep_erase(uuid,uuid) set schema atum;

drop function atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean);
alter function atum_private.agent_home_authority_admit_pre_0328(uuid,uuid,text,jsonb,text,boolean)
  rename to agent_home_authority_admit;
alter function atum_private.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean) set schema atum;

drop function atum.cloud_controller_agent(uuid,text,uuid,jsonb);
alter function atum_private.cloud_controller_agent_pre_0328(uuid,text,uuid,jsonb)
  rename to cloud_controller_agent;
alter function atum_private.cloud_controller_agent(uuid,text,uuid,jsonb) set schema atum;

drop function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb);
alter function atum_private.cloud_controller_occurrence_pre_0328(uuid,text,uuid,jsonb)
  rename to cloud_controller_occurrence;
alter function atum_private.cloud_controller_occurrence(uuid,text,uuid,jsonb) set schema atum;

drop function atum.agent_sweep_native_publication_stage_allowed(uuid,uuid,uuid);
alter function atum_private.agent_sweep_native_publication_stage_allowed_pre_0328(uuid,uuid,uuid)
  rename to agent_sweep_native_publication_stage_allowed;
alter function atum_private.agent_sweep_native_publication_stage_allowed(uuid,uuid,uuid) set schema atum;

drop function atum.agent_sweep_pending_publications(integer);
alter function atum_private.agent_sweep_pending_publications_pre_0328(integer)
  rename to agent_sweep_pending_publications;
alter function atum_private.agent_sweep_pending_publications(integer) set schema atum;

drop function atum_private.agent_sweep_suppress_offer(uuid,text);
alter function atum_private.agent_sweep_suppress_offer_pre_0328(uuid,text)
  rename to agent_sweep_suppress_offer;
drop function atum_private.agent_sweep_settle_valid(jsonb);
alter function atum_private.agent_sweep_settle_valid_pre_0328(jsonb)
  rename to agent_sweep_settle_valid;

drop function atum_private.agent_sweep_settle_v11(uuid,uuid,text,jsonb);
drop function atum_private.agent_sweep_cloud_release_v11(uuid,text,uuid,jsonb);
drop function atum_private.agent_sweep_release_v11(uuid,uuid,text,uuid,jsonb);
drop function atum_private.agent_sweep_release_valid_v11(jsonb);
drop function atum_private.agent_sweep_claim_v11(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean);
drop function atum_private.agent_sweep_cloud_dispatch_v11(uuid,text,uuid,jsonb);
drop function atum_private.agent_sweep_native_dispatch_v11(uuid,uuid,jsonb,text,boolean);
drop function atum_private.agent_sweep_cancel_claim_v11(uuid,text,timestamptz);
drop function atum_private.agent_sweep_ensure_v11(uuid,uuid);
drop function atum_private.agent_sweep_warmup_activate(uuid);
drop function atum_private.agent_sweep_response_v11(jsonb,text,integer,timestamptz,timestamptz);
drop function atum_private.agent_sweep_policy_json_v11(atum_private.agent_sweep_policy,timestamptz,timestamptz);
drop function atum_private.agent_sweep_next_normal_due(uuid,timestamptz,timestamptz);
drop function atum_private.agent_sweep_effective_limits(timestamptz,timestamptz);
drop function atum_private.agent_sweep_warmup_due(timestamptz,integer,text,integer,integer);
drop function atum_private.agent_sweep_local_window(timestamptz,text,integer,integer);
drop function atum_private.agent_sweep_warmup_lifecycle();
drop function atum_private.agent_sweep_warmup_retire();
drop function atum_private.agent_sweep_warmup_zone_changed();
drop function atum_private.agent_sweep_occurrence_profile();
drop function atum_private.agent_sweep_hold_native_warmup_publication();
drop function atum_private.agent_sweep_warmup_publication_receipt();
drop function atum_private.agent_sweep_warmup_setting_change();

drop index atum_private.cloud_occurrences_warmup_offer_once;
drop index atum_private.cloud_occurrences_live_sweep_per_agent;
drop index atum_private.cloud_occurrences_sweep_claim_request;
alter table atum_private.cloud_occurrences
  drop constraint cloud_occurrences_delivery_record_check,
  drop constraint cloud_occurrences_sweep_result_check,
  drop constraint cloud_occurrences_warmup_index_check,
  drop constraint cloud_occurrences_skip_reason_check,
  drop constraint cloud_occurrences_sweep_release_check,
  drop constraint cloud_occurrences_sweep_protocol_check,
  drop constraint cloud_occurrences_sweep_policy_version_check,
  drop constraint cloud_occurrences_scheduled_namespace_check,
  drop constraint cloud_occurrences_sweep_identity_check,
  drop constraint cloud_occurrences_kind_check,
  drop column sweep_warmup_index,
  drop column sweep_protocol_profile,
  drop column sweep_release_result,
  add constraint cloud_occurrences_skip_reason_check check(
    skip_reason in ('missed','unfunded','capacity_unavailable','stopped','revoked','access_ended')),
  add constraint cloud_occurrences_kind_check check(kind in ('scheduled','followup_sweep')),
  add constraint cloud_occurrences_sweep_identity_check check(
    (kind='followup_sweep')=(schedule_id='sys_followup_sweep_v1' and execution_home is not null)),
  add constraint cloud_occurrences_scheduled_namespace_check check(
    kind='followup_sweep' or schedule_id not like 'sys\_%' escape '\'),
  add constraint cloud_occurrences_sweep_policy_version_check check(sweep_policy_version=1),
  add constraint cloud_occurrences_sweep_result_check check(
    kind<>'followup_sweep' or
    (sweep_settings_revision is not null and sweep_policy_version=1
      and sweep_claim_request is not null and sweep_claim_fingerprint is not null
      and (state not in ('completed','skipped') or state='skipped' or
        sweep_result_fingerprint is not null and sweep_settlement_request_hash is not null
        and sweep_terminal_disposition is not null and sweep_receipt_id is not null
        and sweep_settlement_result is not null))),
  add constraint cloud_occurrences_delivery_record_check check (
    (delivery_disposition is null and delivery_queue_seq is null and delivery_home_generation is null)
    or (delivery_disposition is not null and kind='followup_sweep' and execution_home='mac'
      and delivery_disposition='silent' and delivery_queue_seq is null and delivery_home_generation is null
      and state='completed' and outcome='answered' and published_event is null)
    or (delivery_disposition is not null and delivery_queue_seq is not null and delivery_home_generation is not null
      and state='completed' and transaction_id is not null
      and (delivery_disposition<>'silent' or (outcome='answered' and published_event is null))));
create unique index cloud_occurrences_live_sweep_per_agent
  on atum_private.cloud_occurrences(agent)
  where kind='followup_sweep' and state in ('claimed','dispatched');
create unique index cloud_occurrences_sweep_claim_request
  on atum_private.cloud_occurrences(agent,sweep_claim_request)
  where kind='followup_sweep';

alter table atum_private.agent_sweep_state
  drop constraint agent_sweep_state_warmup_shape_check,
  drop constraint agent_sweep_state_checks_held_warmup_check,
  drop constraint agent_sweep_state_checks_used_warmup_check,
  drop constraint agent_sweep_state_models_held_warmup_check,
  drop constraint agent_sweep_state_models_used_warmup_check,
  drop constraint agent_sweep_state_checks_total_warmup_check,
  drop constraint agent_sweep_state_models_total_warmup_check,
  drop constraint agent_sweep_state_warmup_release_check,
  drop column warmup_release_count,
  drop column warmup_next_due_at,
  drop column warmup_next_index,
  drop column warmup_anchor_at;

-- The warm-up peaked at 24/16 counters. Preserve the durable used counts, clamp them to the
-- baseline ceilings, and release only the transient holds that no longer fit.
update atum_private.agent_sweep_state set
  checks_used=least(checks_used,12),
  checks_held=least(checks_held,greatest(0,12-least(checks_used,12))),
  models_used=least(models_used,8),
  models_held=least(models_held,greatest(0,8-least(models_used,8)));

alter table atum_private.agent_sweep_state
  add constraint agent_sweep_state_checks_held_check check(checks_held between 0 and 12),
  add constraint agent_sweep_state_checks_used_check check(checks_used between 0 and 12),
  add constraint agent_sweep_state_models_held_check check(models_held between 0 and 8),
  add constraint agent_sweep_state_models_used_check check(models_used between 0 and 8),
  add constraint agent_sweep_state_checks_total_check check(checks_held+checks_used<=12),
  add constraint agent_sweep_state_models_total_check check(models_held+models_used<=8);

alter table atum_private.agent_sweep_policy drop constraint agent_sweep_policy_version_check;
update atum_private.agent_sweep_policy set version=1,
  definition_digest='54cc890372a044d51000e37a30b66f2fc3a6bd7b18900268bcfea36749be67aa',
  policy_digest=encode(extensions.digest(convert_to(
    'atum.agent-sweep/1|08-21|7200000|600000|120|8000|1000|12|8|2|nguyet-thuc|medium','utf8'),
    'sha256'),'hex'),updated_at=clock_timestamp() where singleton;
alter table atum_private.agent_sweep_policy
  drop constraint agent_sweep_policy_warmup_offsets_check,
  drop constraint agent_sweep_policy_warmup_compute_check,
  drop constraint agent_sweep_policy_warmup_release_check,
  drop column warmup_release_backoff_ms,
  drop column warmup_release_limit,
  drop column warmup_active_compute_seconds,
  drop column warmup_offsets_ms,
  drop column warmup_cutover_at,
  add constraint agent_sweep_policy_version_check check(version=1);

revoke all on function atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb),
  atum.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean),
  atum.matrix_agent_sweep_setting_mutate(uuid,uuid,jsonb),atum.agent_sweep_erase(uuid,uuid),
  atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean),
  atum.cloud_controller_agent(uuid,text,uuid,jsonb),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb),
  atum.agent_sweep_native_publication_stage_allowed(uuid,uuid,uuid),
  atum.agent_sweep_pending_publications(integer)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb),
  atum.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean),
  atum.matrix_agent_sweep_setting_mutate(uuid,uuid,jsonb),atum.agent_sweep_erase(uuid,uuid),
  atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean),
  atum.cloud_controller_agent(uuid,text,uuid,jsonb),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb),
  atum.agent_sweep_native_publication_stage_allowed(uuid,uuid,uuid),
  atum.agent_sweep_pending_publications(integer)
  to service_role;

commit;
