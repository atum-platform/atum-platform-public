-- Roll callers and the Company AI controller back first.  Identity, custody,
-- observations and uncertain provider effects are retained rather than erased.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.company_ai_agents') is null then
    raise exception '0321 rollback refused: migration is not applied';
  end if;
  if exists(select 1 from atum_private.company_ai_identity_jobs)
    or exists(select 1 from atum_private.company_ai_agents)
    or exists(select 1 from atum_private.company_ai_config_requests)
    or exists(select 1 from atum_private.company_ai_service_observations)
    or exists(select 1 from atum_private.company_ai_session_operations)
    or exists(select 1 from atum_private.company_ai_custody)
  then raise exception '0321 rollback refused: retained Company AI identity or effect state exists'; end if;
end
$guard$;

drop trigger if exists company_ai_channel_sync on atum_private.company_channels;
drop trigger if exists company_ai_workspace_enqueue on atum_private.company_workspaces;

drop function if exists atum.company_ai_membership_reconciled(uuid,text,jsonb);
drop function if exists atum.company_ai_channel_members(uuid,text,uuid,uuid);
drop function if exists atum.company_ai_membership_work(uuid,text,text);
drop function if exists atum_private.company_ai_membership_plan(uuid,text,uuid,uuid);
drop function if exists atum_private.company_ai_service_user(text,uuid,text,uuid,bigint);
drop function if exists atum.company_ai_controller(uuid,text,uuid,text,jsonb);
drop function if exists atum_private.company_ai_assert_term(uuid,text,uuid,bigint,bigint,uuid,text);
drop function if exists atum.company_ai_configure(uuid,uuid,jsonb);
drop function if exists atum.company_ai_read(uuid,uuid);
drop function if exists atum.company_ai_identity_bound(uuid,text,uuid,uuid,uuid,text,text,text);
drop function if exists atum.company_ai_assignment_work(uuid,text,text);
drop function if exists atum_private.company_ai_binding_private(atum_private.company_ai_agents);
drop function if exists atum_private.company_ai_channel_sync();
drop function if exists atum_private.company_ai_workspace_enqueue();
drop function if exists atum.company_ai_ensure(uuid);
drop function if exists atum_private.company_ai_view(uuid,uuid);
drop function if exists atum_private.company_ai_current_state(atum_private.company_ai_agents);

drop table atum_private.company_ai_service_observations;
drop table atum_private.company_ai_channel_memberships;
drop table atum_private.company_ai_config_requests;
drop index atum_private.company_ai_one_pending_session;
drop table atum_private.company_ai_session_operations;
drop table atum_private.company_ai_custody;
drop table atum_private.company_ai_leases;
drop table atum_private.company_ai_agents;
drop table atum_private.company_ai_identity_jobs;

alter table atum_private.cloud_enrollments
  drop constraint cloud_enrollments_kind_check,
  drop constraint cloud_enrollments_check,
  add constraint cloud_enrollments_kind_check check(kind in ('cloud','owner_reader')),
  add constraint cloud_enrollments_check check(
    (kind='cloud' and agent is not null) or (kind='owner_reader' and agent is null));
alter table atum.matrix_executors
  drop constraint matrix_executors_kind_check,
  add constraint matrix_executors_kind_check check(kind in ('local','cloud','owner_reader'));

commit;
