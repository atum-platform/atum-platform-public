-- Operational rollback for an unused 0323 authority island. Once any Company
-- AI run/reservation/outbox exists, rollback refuses: drain and forward-repair
-- instead of erasing money or publication evidence.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('atum_private.company_ai_runs') is null
    or to_regprocedure('atum.company_ai_intake(uuid,text,jsonb,jsonb)') is null then
    raise exception '0323 rollback refused: migration is absent or partial';
  end if;
  if exists(select 1 from atum_private.company_ai_runs)
    or exists(select 1 from atum_private.company_funding_reservations where scope_kind='company_channel')
    or exists(select 1 from atum.cloud_admission_reservations where funding='company_wallet')
    or exists(select 1 from atum_private.cloud_model_grants where funding='company_wallet') then
    raise exception '0323 rollback refused: Company AI execution or financial evidence exists';
  end if;
end
$guard$;

drop trigger company_ai_execution_fence_0323 on atum_private.company_ai_agents;
drop trigger company_ai_funding_policy_ensure on atum_private.company_ai_agents;
drop trigger company_funding_policy_defaults_0323 on atum_private.company_funding_policy;
drop trigger company_funding_reservation_defaults_0323 on atum_private.company_funding_reservations;

drop function atum.company_ai_intake(uuid,text,jsonb,jsonb);
drop function atum.company_ai_stop(uuid,uuid,uuid,jsonb);
drop function atum.company_ai_agent(uuid,text,uuid,jsonb);
drop function atum.company_ai_invocation(uuid,text,uuid,jsonb);
drop function atum.company_ai_context(uuid,text,uuid,jsonb);
drop function atum.company_ai_publish_check(uuid,uuid,text,bigint);
drop function atum.company_funding_reserve_v2(uuid,bigint,integer);
drop function atum.company_funding_check_v2(uuid);
drop function atum.company_funding_settle_v2(uuid,jsonb,integer,text);
drop function atum_private.company_ai_complete_0323(uuid,uuid,uuid,uuid,text,integer);
drop function atum_private.company_ai_publish_withhold_0323(
  atum_private.company_ai_runs,atum_private.company_ai_outbox_commits,text);
drop function atum_private.company_ai_executor_term(uuid,text,uuid,text);
drop function atum_private.company_funding_authority_current(atum_private.company_funding_reservations);
drop function atum_private.company_funding_projection_v2(atum_private.company_funding_reservations,text);
drop function atum_private.company_ai_scope_current(uuid);
drop function atum_private.company_ai_execution_fence_0323();
drop function atum_private.company_ai_funding_policy_ensure();
drop function atum_private.company_funding_policy_defaults_0323();
drop function atum_private.company_funding_reservation_defaults_0323();
drop function atum_private.company_funding_close_0323(
  atum.cloud_admission_reservations,text,text,bigint,integer);

drop function atum.cloud_model_grant_check(text,uuid,text);
alter function atum_private.cloud_model_grant_check_pre_0323(text,uuid,text)
  rename to cloud_model_grant_check;
alter function atum_private.cloud_model_grant_check(text,uuid,text) set schema atum;

drop function atum.cloud_admission_model_reserve(uuid,text,text,bigint);
alter function atum_private.cloud_admission_model_reserve_pre_0323(uuid,text,text,bigint)
  rename to cloud_admission_model_reserve;
alter function atum_private.cloud_admission_model_reserve(uuid,text,text,bigint) set schema atum;

drop function atum.cloud_admission_settle(uuid,text,jsonb,integer);
alter function atum_private.cloud_admission_settle_pre_0323(uuid,text,jsonb,integer)
  rename to cloud_admission_settle;
alter function atum_private.cloud_admission_settle(uuid,text,jsonb,integer) set schema atum;

drop function atum_private.cloud_admission_close(
  atum.cloud_admission_reservations,text,text,bigint,integer);
alter function atum_private.cloud_admission_close_pre_0323(
  atum.cloud_admission_reservations,text,text,bigint,integer)
  rename to cloud_admission_close;

alter table atum_private.cloud_model_grants
  drop constraint cloud_model_grants_company_task_fk_0323,
  drop constraint cloud_model_grants_company_funding_fk_0323,
  drop constraint cloud_model_grants_company_0323,
  drop constraint cloud_model_grants_task_kind_0323,
  drop constraint cloud_model_grants_funding_0323,
  drop column company_lease_id,
  drop column company_lease_token,
  drop column company_task,
  drop column company_funding_reservation,
  alter column lease_token set not null,
  add constraint cloud_model_grants_funding_check check(funding in ('trial','wallet')),
  add constraint cloud_model_grants_task_kind_check check(task_kind in ('chat','followup_sweep'));

alter table atum_private.company_ai_runs
  drop constraint company_ai_runs_reservation_fk_0323;
alter table atum.cloud_admission_reservations
  drop constraint cloud_admission_company_task_fk_0323,
  drop constraint cloud_admission_company_funding_fk_0323,
  drop constraint cloud_admission_reservations_company_0323,
  drop constraint cloud_admission_reservations_wallet_0323,
  drop constraint cloud_admission_reservations_trial_0323,
  drop constraint cloud_admission_reservations_funding_0323,
  drop column company_task,
  drop column company_funding_reservation,
  add constraint cloud_admission_reservations_funding_check check(funding in ('trial','wallet')),
  add constraint cloud_admission_reservations_check check((funding='trial')=(trial_grant is not null)),
  add constraint cloud_admission_reservations_check1 check((funding='wallet')=(wallet_hold is not null));

alter table atum_private.company_funding_reservations
  drop constraint company_funding_cloud_admission_fk_0323,
  drop constraint company_funding_reservations_company_agent_0323,
  drop constraint company_funding_reservations_company_task_0323,
  drop constraint company_funding_reservations_company_channel_0323,
  drop constraint company_funding_reservations_legacy_request_0323,
  drop constraint company_funding_reservations_task_0323,
  drop constraint company_funding_reservations_shape_0323,
  drop constraint company_funding_reservations_digest_0323,
  drop constraint company_funding_reservations_charge_0323,
  drop constraint company_funding_reservations_compute_0323,
  drop constraint company_funding_reservations_model_0323,
  drop constraint company_funding_reservations_scope_0323,
  drop column created_at,
  drop column settlement_fingerprint,
  drop column settlement_key,
  drop column charged,
  drop column revoked_at,
  drop column cloud_admission_reservation,
  drop column compute_seconds,
  drop column model_ceiling,
  drop column publication_scope_digest,
  drop column source_generation,
  drop column channel_generation,
  drop column authority_generation,
  drop column agent,
  drop column task,
  drop column channel_admission_generation,
  drop column channel,
  drop column requester_membership_epoch,
  drop column requester,
  drop column scope_kind,
  alter column audience_generation set not null,
  alter column request set not null,
  alter column actor set not null,
  alter column project set not null,
  add constraint company_funding_reservations_actor_request_key unique(actor,request);

drop table atum_private.company_ai_outbox_commits;
drop table atum_private.company_ai_task_source_grants;
drop table atum_private.company_ai_stop_requests;
drop table atum_private.company_ai_run_corrections;
drop table atum_private.company_ai_runs;

alter table atum_private.company_funding_policy
  drop constraint company_funding_policy_requester_daily_0323,
  drop constraint company_funding_policy_company_daily_0323,
  drop constraint company_funding_policy_compute_0323,
  drop constraint company_funding_policy_model_digest_0323,
  drop column requester_daily_limit_micro_protons,
  drop column company_daily_limit_micro_protons,
  drop column compute_seconds,
  drop column model_policy_digest;

revoke all on function atum.cloud_admission_model_reserve(uuid,text,text,bigint),
  atum.cloud_admission_settle(uuid,text,jsonb,integer),
  atum.cloud_model_grant_check(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_admission_model_reserve(uuid,text,text,bigint)
  to ledger_service;
grant execute on function atum.cloud_admission_settle(uuid,text,jsonb,integer)
  to service_role,ledger_service;
grant execute on function atum.cloud_model_grant_check(text,uuid,text)
  to ledger_service;

commit;
