\set ON_ERROR_STOP on
-- Read-only postflight after each owner-approved migration batch.
-- Required psql variable: batch_max.
-- STAGING_UPGRADE_BATCH_MAXIMA=0034,0037,0038,0041,0043,0045

\if :{?batch_max}
\else
  \echo 'STAGING_UPGRADE_POSTFLIGHT_INVALID missing_batch_max'
  select 1 / 0 as staging_upgrade_postflight_invalid;
\endif

select :'batch_max' in ('0034', '0037', '0038', '0041', '0043', '0045') as known_batch,
       :'batch_max' in ('0037', '0038', '0041', '0043', '0045') as after_0037,
       :'batch_max' in ('0038', '0041', '0043', '0045') as after_0038,
       :'batch_max' in ('0041', '0043', '0045') as after_0041,
       :'batch_max' in ('0043', '0045') as after_0043,
       :'batch_max' = '0045' as after_0045
\gset staging_

\if :staging_known_batch
\else
  \echo 'STAGING_UPGRADE_POSTFLIGHT_INVALID unknown_batch_max'
  select 1 / 0 as staging_upgrade_postflight_invalid;
\endif

begin;
set transaction read only;
set local statement_timeout = '30s';

with canonical_versions as (
  select version
  from supabase_migrations.schema_migrations
  where version ~ '^[0-9]{4}$'
), duplicate_participants as (
  select conversation_id, user_id
  from atum.conversation_participants
  where user_id is not null
  group by conversation_id, user_id
  having count(*) > 1
), duplicate_message_keys as (
  select conversation_id, sender_id, metadata ->> 'client_message_id'
  from atum.messages
  where sender_type = 'user' and metadata ? 'client_message_id'
  group by conversation_id, sender_id, metadata ->> 'client_message_id'
  having count(*) > 1
), duplicate_credential_hashes as (
  select secret_hash
  from atum.app_service_credentials
  group by secret_hash
  having count(*) > 1
), protected_counts as (
  select
    (select count(*) from auth.users) as auth_users,
    (select count(*) from atum.conversations) as conversations,
    (select count(*) from atum.messages) as messages,
    (select count(*) from atum.specialist_turn_jobs) as specialist_jobs,
    (select count(*) from atum.memory_entries) as memory_entries,
    (select count(*) from atum.memory_accesses) as memory_accesses,
    (select count(*) from atum.action_executions) as action_executions,
    (select count(*) from atum.device_installations) as device_installations,
    (select count(*) from atum.device_credentials) as device_credentials
)
-- STAGING_UPGRADE_OUTPUT
select
  :'batch_max' as expected_batch_max,
  (select max(version) from canonical_versions) as canonical_max,
  (select count(*) from canonical_versions where version > :'batch_max') as canonical_versions_above_batch,
  (select count(*) from supabase_migrations.schema_migrations where version like '20260508%')
    as preserved_moon_history_count,
  (select coalesce(string_agg(version, ',' order by version), '')
   from supabase_migrations.schema_migrations where version like '20260508%')
    as preserved_moon_history_versions,
  (select count(*) from supabase_migrations.schema_migrations where version !~ '^[0-9]{4}$')
    as noncanonical_history_count,
  (select coalesce(string_agg(version, ',' order by version), '')
   from supabase_migrations.schema_migrations where version !~ '^[0-9]{4}$')
    as noncanonical_history_versions,
  coalesce((select enabled from atum.conversation_provider_settings where singleton), true)
    as conversation_provider_enabled,
  (select count(*) from atum.conversation_provider_policies
   where policy_id = 'anonymous.match.v1' and status = 'enabled') as enabled_anonymous_policies,
  (select count(*) from atum.specialist_turn_jobs where status in ('pending', 'processing'))
    as active_specialist_jobs,
  (select count(*) from atum.action_executions
   where state in ('approved', 'queued', 'waiting', 'claimed', 'running', 'partial', 'uncertain'))
    as active_action_executions,
  (select count(*) from atum.action_execution_attempts
   where state in ('claimed', 'running', 'uncertain')) as unsettled_action_attempts,
  (select count(*) from duplicate_participants) as duplicate_participant_pairs,
  (select count(*) from duplicate_message_keys) as duplicate_message_client_ids,
  (select count(*) from duplicate_credential_hashes) as duplicate_credential_hash_count,
  (select count(*) from information_schema.columns
   where table_schema = 'atum' and table_name = 'device_installations'
     and column_name = 'capabilities') as capabilities_column_count,
  (select is_nullable from information_schema.columns
   where table_schema = 'atum' and table_name = 'device_installations'
     and column_name = 'capabilities') as capabilities_is_nullable,
  (select column_default from information_schema.columns
   where table_schema = 'atum' and table_name = 'device_installations'
     and column_name = 'capabilities') as capabilities_column_default,
  (select count(*) from pg_constraint
   where conrelid = 'atum.device_installations'::regclass
     and conname = 'device_installations_capabilities_check'
     and convalidated
     and pg_get_constraintdef(oid) = 'CHECK ((cardinality(capabilities) <= 256))')
    as capabilities_validated_bound_count,
  protected.auth_users,
  protected.conversations,
  protected.messages,
  protected.specialist_jobs,
  protected.memory_entries,
  protected.memory_accesses,
  protected.action_executions,
  protected.device_installations,
  protected.device_credentials,
  md5(concat_ws('|', protected.auth_users, protected.conversations, protected.messages,
    protected.specialist_jobs, protected.memory_entries, protected.memory_accesses,
    protected.action_executions, protected.device_installations, protected.device_credentials))
    as protected_counts_fingerprint,
  (select count(*)
   from atum.action_executions execution
   join atum.action_proposals proposal
     on proposal.id = execution.proposal_id
    and proposal.state = 'approved'
    and execution.approved_at = proposal.approved_at
   join atum.app_subjects subject
     on subject.id = proposal.identity_subject_id
    and subject.status = 'active'
    and subject.is_primary
   where execution.executor_kind = 'device') as eligible_device_execution_count,
  (select count(*)
   from atum.action_executions execution
   join atum.action_proposals proposal
     on proposal.id = execution.proposal_id
    and proposal.state = 'approved'
    and execution.approved_at = proposal.approved_at
   join atum.app_subjects subject
     on subject.id = proposal.identity_subject_id
    and subject.status = 'active'
    and subject.is_primary
   where execution.executor_kind = 'device'
     and execution.execution_request is not null) as populated_eligible_execution_request_count,
  (select md5(coalesce(string_agg(execution.id::text, ',' order by execution.id), ''))
   from atum.action_executions execution
   join atum.action_proposals proposal
     on proposal.id = execution.proposal_id
    and proposal.state = 'approved'
    and execution.approved_at = proposal.approved_at
   join atum.app_subjects subject
     on subject.id = proposal.identity_subject_id
    and subject.status = 'active'
    and subject.is_primary
   where execution.executor_kind = 'device') as eligible_device_execution_fingerprint
from protected_counts protected;

\if :staging_after_0037
select has_function_privilege(
  'service_role',
  'atum.ensure_specialist_conversation(uuid,text,text)',
  'EXECUTE'
) as service_role_can_execute_ungated_specialist_conversation;
\endif

\if :staging_after_0038
select
  (select count(*) from atum.memory_entries
   where category in ('health', 'concern', 'spiritual') and sensitivity <> 'sensitive')
    as remaining_sensitivity_repairs,
  (select convalidated from pg_constraint
   where conrelid = 'atum.memory_entries'::regclass
     and conname = 'memory_entries_protected_category_floor') as sensitivity_constraint_validated,
  (select tgenabled from pg_trigger
   where tgrelid = 'atum.memory_entries'::regclass
     and tgname = 'memory_entries_enforce_provenance') as provenance_trigger_state,
  (select md5(coalesce(string_agg(id::text, ',' order by id), ''))
   from atum.memory_entries
   where category in ('health', 'concern', 'spiritual'))
    as protected_category_identity_fingerprint,
  (select md5(coalesce(string_agg(id::text, ',' order by id), ''))
   from atum.memory_entries
   where category in ('health', 'concern', 'spiritual')
     and sensitivity = 'sensitive')
    as protected_category_sensitive_identity_fingerprint;
\endif

\if :staging_after_0041
select
  (select count(*) from atum.device_credentials
   where state in ('active', 'rotated') and not ('agent' = any(scopes)))
    as active_credentials_missing_agent_scope,
  (select count(*) from atum.device_credentials
   where state in ('active', 'rotated') and 'agent' = any(scopes))
    as credential_agent_scope_count_after,
  (select md5(coalesce(string_agg(
      concat_ws(':', id::text, array_to_string(array_remove(scopes, 'agent'), ',')),
      ',' order by id
    ), ''))
   from atum.device_credentials
   where state in ('active', 'rotated')) as scopes_without_agent_fingerprint,
  (select count(*) from atum.agent_sessions) as agent_sessions,
  (select count(*) from atum.agent_session_requests) as agent_session_requests,
  (select count(*) from atum.agent_action_grants) as agent_action_grants,
  (select count(*) from atum.agent_receipts) as agent_receipts,
  (select count(*) from atum.action_executions where agent_session_id is not null)
    as historical_executions_with_agent_session;
\endif

\if :staging_after_0043
select
  (select count(*) from atum.andy_canary_memory_decisions) as andy_canary_memory_decisions,
  has_table_privilege('service_role', 'atum.andy_canary_memory_decisions', 'INSERT')
    as service_role_can_insert_andy_decisions;
\endif

\if :staging_after_0045
select
  atum.safe_memory_origin_display_name('Moon', 'moon') as safe_named_origin,
  atum.safe_memory_origin_display_name(E'\n\t', 'moon') as safe_fallback_origin,
  (select count(*) from pg_proc procedure
   join pg_namespace namespace on namespace.oid = procedure.pronamespace
   where namespace.nspname = 'atum'
     and procedure.proname = 'load_specialist_turn_context'
     and pg_get_function_identity_arguments(procedure.oid) = 'target_job_id uuid, target_lease_token uuid')
    as exact_context_loader_signature_count;
\endif

commit;
