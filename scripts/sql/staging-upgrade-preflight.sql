\set ON_ERROR_STOP on
-- Read-only I1 staging evidence for the owner-gated 0031 -> 0045 upgrade.
-- STAGING_UPGRADE_BASELINE_VERSIONS=0001,0002,0003,0004,0005,0006,0007,0008,0012,0013,0014,0015,0016,0017,0018,0019,0020,0021,0022,0023,0024,0025,0026,0027,0028,0029,0030,0031
-- UUID arrays are capped at 1,000 rows. A false *_ids_complete result is a STOP.

begin;
set transaction read only;
set local statement_timeout = '30s';

with required_versions(version) as (
  values
    ('0001'), ('0002'), ('0003'), ('0004'), ('0005'), ('0006'), ('0007'), ('0008'),
    ('0012'), ('0013'), ('0014'), ('0015'), ('0016'), ('0017'), ('0018'), ('0019'),
    ('0020'), ('0021'), ('0022'), ('0023'), ('0024'), ('0025'), ('0026'), ('0027'),
    ('0028'), ('0029'), ('0030'), ('0031')
), canonical_versions as (
  select version
  from supabase_migrations.schema_migrations
  where version ~ '^[0-9]{4}$'
), missing_baseline_versions as (
  select required.version
  from required_versions required
  where not exists (
    select 1 from canonical_versions applied where applied.version = required.version
  )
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
), device_execution_backfill as (
  select
    count(*) as affected_count,
    md5(coalesce(string_agg(execution.id::text, ',' order by execution.id), '')) as affected_fingerprint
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
), device_execution_backfill_ids as (
  select coalesce(array_agg(id order by id), '{}'::uuid[]) as affected_ids
  from (
    select execution.id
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
    order by execution.id limit 1000
  ) bounded
), sensitivity_repair as (
  select
    count(*) as affected_count,
    md5(coalesce(string_agg(id::text, ',' order by id), '')) as affected_fingerprint
  from atum.memory_entries
  where category in ('health', 'concern', 'spiritual')
    and sensitivity <> 'sensitive'
), sensitivity_repair_ids as (
  select coalesce(array_agg(id order by id), '{}'::uuid[]) as affected_ids
  from (
    select id from atum.memory_entries
    where category in ('health', 'concern', 'spiritual')
      and sensitivity <> 'sensitive'
    order by id limit 1000
  ) bounded
), protected_category_state as (
  select
    md5(coalesce(string_agg(id::text, ',' order by id), ''))
      as protected_category_identity_fingerprint,
    md5(coalesce(string_agg(id::text, ',' order by id)
      filter (where sensitivity = 'sensitive'), ''))
      as protected_category_sensitive_identity_fingerprint
  from atum.memory_entries
  where category in ('health', 'concern', 'spiritual')
), credential_scope_repair as (
  select
    count(*) as affected_count,
    md5(coalesce(string_agg(id::text, ',' order by id), '')) as affected_fingerprint
  from atum.device_credentials
  where state in ('active', 'rotated')
    and not ('agent' = any(scopes))
), credential_scope_repair_ids as (
  select coalesce(array_agg(id order by id), '{}'::uuid[]) as affected_ids
  from (
    select id from atum.device_credentials
    where state in ('active', 'rotated')
      and not ('agent' = any(scopes))
    order by id limit 1000
  ) bounded
), credential_scope_state as (
  select
    count(*) filter (where 'agent' = any(scopes)) as existing_agent_scope_count,
    md5(coalesce(string_agg(
      concat_ws(':', id::text, array_to_string(array_remove(scopes, 'agent'), ',')),
      ',' order by id
    ), '')) as scopes_without_agent_fingerprint
  from atum.device_credentials
  where state in ('active', 'rotated')
)
-- STAGING_UPGRADE_OUTPUT
select
  current_database() as database_name,
  inet_server_addr() as server_address,
  inet_server_port() as server_port,
  current_setting('server_version_num') as server_version_num,
  (select count(*) from canonical_versions) as canonical_version_count,
  (select max(version) from canonical_versions) as canonical_max,
  (select coalesce(string_agg(version, ',' order by version), '') from missing_baseline_versions)
    as missing_baseline_versions,
  (select count(*) from canonical_versions where version > '0031') as canonical_versions_above_baseline,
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
  (select count(*) from atum.specialist_turn_jobs where status in ('pending', 'processing'))
    as active_specialist_jobs,
  (select count(*) from atum.specialist_turn_jobs
   where status = 'processing' and lease_expires_at > now()) as live_specialist_leases,
  (select count(*) from atum.specialist_turn_jobs
   where status = 'processing' and lease_expires_at <= now()) as stale_specialist_leases,
  (select count(*) from atum.action_executions
   where state in ('approved', 'queued', 'waiting', 'claimed', 'running', 'partial', 'uncertain'))
    as active_action_executions,
  (select count(*) from atum.action_execution_attempts
   where state in ('claimed', 'running', 'uncertain')) as unsettled_action_attempts,
  (select count(*) from atum.action_execution_attempts
   where state in ('claimed', 'running', 'uncertain') and lease_expires_at > now())
    as live_action_attempt_leases,
  (select count(*) from atum.action_execution_attempts
   where state in ('claimed', 'running', 'uncertain') and lease_expires_at <= now())
    as stale_action_attempt_leases,
  (select count(*) from atum.device_pairings where state = 'issued') as issued_device_pairings,
  coalesce((select enabled from atum.conversation_provider_settings where singleton), true)
    as conversation_provider_enabled,
  (select count(*) from atum.conversation_provider_policies
   where policy_id = 'anonymous.match.v1' and status = 'enabled') as enabled_anonymous_policies,
  (select status from atum.apps where slug = 'andy') as andy_app_status,
  (select count(*) from atum.app_service_credentials
   where revoked_at is null and (expires_at is null or expires_at > now())) as live_app_credentials,
  (select count(*) from atum.app_service_credentials
   where revoked_at is null and direction = 'platform_to_app') as live_platform_to_app_credentials,
  (select count(*) from atum.app_service_credentials
   where revoked_at is null and direction = 'app_to_platform') as live_app_to_platform_credentials,
  (select count(*) from atum.device_credentials
   where state in ('active', 'rotated') and 'agent' = any(scopes)) as existing_agent_scope_credentials,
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
  (select count(*) from pg_stat_activity
   where pid <> pg_backend_pid()
     and datname = current_database()
     and backend_type = 'client backend'
     and state <> 'idle'
     and query_start < now() - interval '2 seconds') as competing_queries,
  (select count(*) from pg_stat_activity
   where pid <> pg_backend_pid()
     and datname = current_database()
     and backend_type = 'client backend'
     and state = 'idle in transaction'
     and state_change < now() - interval '30 seconds') as stale_idle_transactions,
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
  device_backfill.affected_count as execution_request_backfill_count,
  device_backfill.affected_fingerprint as execution_request_backfill_fingerprint,
  device_ids.affected_ids as execution_request_backfill_ids,
  device_backfill.affected_count <= 1000 as execution_request_backfill_ids_complete,
  sensitivity.affected_count as sensitivity_repair_count,
  sensitivity.affected_fingerprint as sensitivity_repair_fingerprint,
  sensitivity_ids.affected_ids as sensitivity_repair_ids,
  sensitivity.affected_count <= 1000 as sensitivity_repair_ids_complete,
  protected_category.protected_category_identity_fingerprint,
  protected_category.protected_category_sensitive_identity_fingerprint,
  credential_scope.affected_count as credential_scope_repair_count,
  credential_scope.affected_fingerprint as credential_scope_repair_fingerprint,
  credential_ids.affected_ids as credential_scope_repair_ids,
  credential_scope.affected_count <= 1000 as credential_scope_repair_ids_complete,
  credential_state.existing_agent_scope_count as credential_agent_scope_count_before,
  credential_state.scopes_without_agent_fingerprint
from protected_counts protected
cross join device_execution_backfill device_backfill
cross join device_execution_backfill_ids device_ids
cross join sensitivity_repair sensitivity
cross join sensitivity_repair_ids sensitivity_ids
cross join protected_category_state protected_category
cross join credential_scope_repair credential_scope
cross join credential_scope_repair_ids credential_ids
cross join credential_scope_state credential_state;

commit;
