begin;
set local lock_timeout='10s';
do $guard$
begin
  if exists(select 1 from atum_private.company_ai_runs where scope_kind='company_private_cos')
    or exists(select 1 from atum_private.company_private_cos_pairs where state not in ('uncreated','purged')) then
    raise exception '0395 rollback refused: private CoS runtime data exists';end if;
end $guard$;

drop trigger if exists company_private_cos_membership_sync on atum_private.company_memberships;
drop trigger if exists company_private_cos_funding_policy_ensure on atum_private.company_private_cos_pairs;
drop function if exists atum.company_private_cos_spend(uuid,uuid,date);
drop function if exists atum.company_private_cos_controller(uuid,text,uuid,text,jsonb);
drop function if exists atum.company_private_cos_stop(uuid,uuid,uuid,jsonb);
drop function if exists atum.company_private_cos_receipt(uuid,uuid,uuid);
drop function if exists atum_private.company_private_cos_receipt_json(atum_private.company_ai_runs);
drop function if exists atum_private.company_private_cos_unfunded_stop_receipt_json(atum_private.company_ai_runs);
drop function if exists atum_private.company_private_cos_stop_0395(uuid,uuid,uuid,uuid);
drop function if exists atum_private.company_private_cos_complete_0395(uuid,uuid,uuid,text,integer);
drop function if exists atum.company_private_cos_budget_configure(uuid,uuid,jsonb);
drop function if exists atum.company_private_cos_intake(uuid,text,jsonb,jsonb);
drop function if exists atum.company_private_cos_event_facts(uuid,text,uuid);
drop function if exists atum.company_private_cos_identity_bound(uuid,text,uuid,jsonb);
drop function if exists atum.company_private_cos_identity_bound_pre_r4(uuid,text,uuid,jsonb);
drop function if exists atum.company_private_cos_identity_provisioned(uuid,text,uuid,jsonb);
drop function if exists atum.company_private_cos_identity_recover(uuid,text,uuid,jsonb);
drop function if exists atum.company_private_cos_room_plan(uuid,text,uuid,jsonb);
drop function if exists atum.company_private_cos_teardown_plan(uuid,text,uuid,jsonb);
drop function if exists atum.company_private_cos_teardown_complete(uuid,text,uuid,jsonb);
drop function if exists atum.company_private_cos_identity_plan(uuid,text,uuid,jsonb);
drop function if exists atum.company_private_cos_lifecycle(uuid,text,uuid,text,jsonb);
drop function if exists atum.company_private_cos_session_mode(uuid,text,uuid);
drop function if exists atum.company_private_cos_session_rotate_begin(uuid,text,uuid,jsonb);
drop function if exists atum.company_private_cos_session_retain(uuid,text,uuid,jsonb);
drop function if exists atum_private.company_private_cos_binding_private(uuid);
drop function if exists atum_private.company_private_cos_assert_term(uuid,text,uuid,bigint,bigint,uuid,text);
drop function if exists atum_private.company_private_cos_dispatch_0395(uuid,text,uuid,jsonb);
drop function if exists atum.company_private_cos_work(uuid,text,uuid);
drop function if exists atum.company_private_cos_ensure(uuid,uuid,jsonb);
drop function if exists atum.company_private_cos_read(uuid,uuid);

drop function atum.company_funding_settle_v2(uuid,jsonb,integer,text);
alter function atum.company_funding_settle_v2_pre_0395(uuid,jsonb,integer,text)
  rename to company_funding_settle_v2;
drop function atum.company_funding_reserve_v2(uuid,bigint,integer);
alter function atum.company_funding_reserve_v2_pre_0395(uuid,bigint,integer)
  rename to company_funding_reserve_v2;
drop function atum_private.company_funding_usage_0395(uuid,uuid);
drop function atum_private.company_funding_authority_current(atum_private.company_funding_reservations);
alter function atum_private.company_funding_authority_current_pre_0395(
  atum_private.company_funding_reservations) rename to company_funding_authority_current;
drop function atum_private.company_funding_projection_v2(atum_private.company_funding_reservations,text);
alter function atum_private.company_funding_projection_v2_pre_0395(
  atum_private.company_funding_reservations,text) rename to company_funding_projection_v2;
drop function atum_private.company_ai_scope_current(uuid);
alter function atum_private.company_ai_scope_current_pre_0395(uuid) rename to company_ai_scope_current;
drop function atum.cloud_model_grant_check(text,uuid,text);
alter function atum.cloud_model_grant_check_pre_0395(text,uuid,text) rename to cloud_model_grant_check;

alter table atum_private.company_funding_reservations
  drop constraint company_funding_reservations_shape_0395,
  drop constraint company_funding_reservations_private_pair_0395,
  drop constraint company_funding_reservations_scope_0395,
  drop column membership_incarnation,
  add constraint company_funding_reservations_scope_0323 check(scope_kind in ('legacy_project','company_channel')),
  add constraint company_funding_reservations_shape_0394 check(
    (scope_kind='legacy_project' and project is not null and actor is not null and request is not null
      and audience_generation is not null and requester is null and channel is null and task is null
      and cloud_admission_reservation is null)
    or (scope_kind='company_channel' and actor is null and request is null and audience_generation is null
      and requester is not null and requester_membership_epoch is not null and channel is not null
      and channel_admission_generation is not null and task is not null and agent is not null
      and authority_generation is not null and channel_generation is not null and source_generation is not null
      and publication_scope_digest is not null and cloud_admission_reservation is not null
      and model_ceiling<=ceiling)),
  add constraint company_funding_reservations_company_agent_0323 foreign key(company,agent)
    references atum_private.company_ai_agents(company,agent);

drop index if exists atum_private.company_private_cos_event_once_0395;
alter table atum_private.company_ai_runs
  drop constraint company_ai_runs_scope_0395,
  drop constraint company_ai_runs_private_binding_0395,
  drop column scope_kind,drop column membership_incarnation,drop column private_executor,
  drop column private_room,drop column private_context_epoch,drop column private_home_generation,
  drop column private_profile_digest,drop column private_home_commit,
  drop column private_outbox_transaction,drop column private_published_event,
  alter column channel set not null,alter column channel_admission_generation set not null,
  add constraint company_ai_runs_company_agent_fkey foreign key(company,agent)
    references atum_private.company_ai_agents(company,agent);

drop function if exists atum_private.company_private_cos_membership_sync();
drop function if exists atum_private.company_private_cos_funding_policy_ensure();
drop function if exists atum_private.company_private_cos_retire_financial(uuid);
drop function if exists atum_private.company_private_cos_view(uuid,uuid);
drop function if exists atum_private.company_private_cos_pair_json(atum_private.company_private_cos_pairs);
drop table if exists atum_private.company_private_cos_controller_receipts;
drop table if exists atum_private.company_private_cos_purge_receipts;
drop table if exists atum_private.company_private_cos_budget_requests;
drop table if exists atum_private.company_private_cos_allowances;
drop table if exists atum_private.company_private_cos_ensure_requests;
drop table if exists atum_private.company_private_cos_greetings;
drop table if exists atum_private.company_private_cos_bindings;
drop table if exists atum_private.company_private_cos_identity_jobs;
drop table if exists atum_private.company_private_cos_pairs;
drop table if exists atum_private.company_private_cos_predecessors;

alter table atum_private.company_ai_leases drop constraint company_ai_leases_executor_fkey,
  add constraint company_ai_leases_executor_fkey foreign key(executor)
    references atum_private.company_ai_agents(executor);
alter table atum_private.company_ai_custody drop constraint company_ai_custody_executor_fkey,
  add constraint company_ai_custody_executor_fkey foreign key(executor)
    references atum_private.company_ai_agents(executor);
alter table atum_private.company_ai_session_operations drop constraint company_ai_session_operations_executor_fkey,
  add constraint company_ai_session_operations_executor_fkey foreign key(executor)
    references atum_private.company_ai_agents(executor);

alter table atum_private.cloud_enrollments
  drop constraint cloud_enrollments_kind_check,drop constraint cloud_enrollments_check,
  add constraint cloud_enrollments_kind_check check(kind in ('cloud','owner_reader','company_ai')),
  add constraint cloud_enrollments_check check(
    (kind in ('cloud','company_ai') and agent is not null) or (kind='owner_reader' and agent is null));
alter table atum.matrix_executors drop constraint matrix_executors_kind_check,
  add constraint matrix_executors_kind_check check(kind in ('local','cloud','owner_reader','company_ai'));
commit;
