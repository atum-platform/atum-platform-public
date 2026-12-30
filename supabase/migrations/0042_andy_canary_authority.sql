-- P4A: dormant Andy canary authority. This migration creates no cohort member,
-- grants no memory, and does not make Andy visible. Eligibility remains a
-- server-only shell decision; PostgreSQL owns pairwise identity, bounded
-- selection, content-free decision truth, and the final reply fence.

create table atum.andy_canary_memory_decisions (
  job_id uuid not null references atum.specialist_turn_jobs (id) on delete cascade,
  attempt integer not null check (attempt > 0),
  turn_id uuid not null,
  app_id uuid not null references atum.apps (id) on delete restrict,
  outcome text not null check (outcome in (
    'supplied', 'granted_empty', 'not_authorized', 'revoked', 'changed_during_turn'
  )),
  attempted boolean not null,
  selected_entry_ids uuid[] not null default '{}',
  grant_versions integer[] not null default '{}',
  authority_grant_versions jsonb not null default '{}'::jsonb
    check (jsonb_typeof(authority_grant_versions) = 'object'),
  recorded_at timestamptz not null default now(),
  finalized_at timestamptz,
  primary key (job_id, attempt),
  check (cardinality(selected_entry_ids) = cardinality(grant_versions)),
  check (cardinality(selected_entry_ids) <= 8),
  check ((outcome in ('supplied', 'changed_during_turn')) = (cardinality(selected_entry_ids) > 0)),
  check (0 < all(grant_versions))
);

comment on table atum.andy_canary_memory_decisions is
  'Host-only, content-free truth for each Andy canary attempt. Never serialized to the provider.';

alter table atum.andy_canary_memory_decisions enable row level security;
revoke all on atum.andy_canary_memory_decisions from public, anon, authenticated, service_role;
grant select on atum.andy_canary_memory_decisions to service_role;

-- R3 reserved the identity columns by rejecting every write. P4A permits the
-- only safe activation: one null -> pair transition on a processing Andy job.
-- The composite FK and the checks below bind that pair to the job app/user;
-- every later change remains forbidden.
create or replace function atum.guard_specialist_turn_job_invocation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if new.retry_generation <> 0
       or new.supersedes_job_id is not null
       or new.terminal_reply_id is not null then
      raise exception 'invalid_initial_invocation_state' using errcode = '22023';
    end if;
    if new.identity_installation_id is not null or new.identity_subject_id is not null then
      raise exception 'r3_identity_pins_are_reserved' using errcode = '22023';
    end if;
    if new.invocation_app_version_id is not null then
      perform 1 from atum.app_versions version_entry
      where version_entry.id = new.invocation_app_version_id
        and version_entry.app_id = new.app_id
        and version_entry.status = 'approved'
        and version_entry.conformance_status = 'passed'
      for share of version_entry;
      if not found then raise exception 'invalid_invocation_app_version' using errcode = '22023'; end if;
    end if;
    return new;
  end if;

  if new.invocation_app_version_id is distinct from old.invocation_app_version_id then
    raise exception 'invocation_app_version_is_immutable' using errcode = '22023';
  end if;
  if new.identity_installation_id is distinct from old.identity_installation_id
     or new.identity_subject_id is distinct from old.identity_subject_id then
    if old.identity_installation_id is not null
       or old.identity_subject_id is not null
       or new.identity_installation_id is null
       or new.identity_subject_id is null
       or old.specialist <> 'andy'
       or old.status <> 'processing'
       or not exists (
         select 1 from atum.app_installations installation
         join atum.app_subjects subject on subject.id = installation.subject_id
         where installation.id = new.identity_installation_id
           and installation.subject_id = new.identity_subject_id
           and installation.app_id = old.app_id
           and installation.user_id = old.user_id
           and installation.status = 'active'
           and subject.status = 'active'
       ) then
      raise exception 'invocation_identity_is_immutable' using errcode = '22023';
    end if;
  end if;
  if new.supersedes_job_id is distinct from old.supersedes_job_id then
    raise exception 'invocation_predecessor_is_immutable' using errcode = '22023';
  end if;
  if new.retry_generation < old.retry_generation then
    raise exception 'retry_generation_cannot_move_backward' using errcode = '22023';
  end if;
  if old.terminal_reply_id is not null
     and new.terminal_reply_id is distinct from old.terminal_reply_id then
    raise exception 'terminal_reply_is_immutable' using errcode = '22023';
  end if;
  if old.terminal_reply_id is null and new.terminal_reply_id is not null then
    if new.status <> 'completed' or not exists (
      select 1 from atum.messages message
      where message.id = new.terminal_reply_id
        and message.conversation_id = new.conversation_id
        and message.sender_type = 'specialist'
        and message.sender_id = new.specialist
        and message.metadata ->> 'turn_id' = new.source_message_id::text
        and message.metadata ->> 'dispatch_job_id' = new.id::text
    ) then raise exception 'invalid_terminal_reply' using errcode = '22023'; end if;
  end if;
  return new;
end;
$$;

-- One atomic canary preparation seam. It never reactivates a revoked
-- installation. All four category grants must be live before any entry is
-- selected; denial variants collapse to one provider envelope in the shell.
create function atum.load_andy_canary_turn_context(
  target_job_id uuid,
  target_lease_token uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  job atum.specialist_turn_jobs%rowtype;
  existing_decision atum.andy_canary_memory_decisions%rowtype;
  target_subject atum.app_subjects%rowtype;
  target_installation atum.app_installations%rowtype;
  memory_row record;
  candidate jsonb;
  memory_entries jsonb := '[]'::jsonb;
  memory_snapshot jsonb := '[]'::jsonb;
  selected_ids uuid[] := '{}';
  selected_versions integer[] := '{}';
  authority_versions jsonb := '{}'::jsonb;
  grant_count integer;
  outcome_value text;
begin
  select * into job from atum.specialist_turn_jobs candidate_job
  where candidate_job.id = target_job_id
    and candidate_job.status = 'processing'
    and candidate_job.lease_token = target_lease_token
    and candidate_job.lease_expires_at > now()
    and candidate_job.specialist = 'andy'
  for update;
  if job.id is null then return null; end if;

  -- A duplicated caller holding the same lease/attempt receives the exact
  -- frozen provider context. It must never reselect and overwrite truth while
  -- the first caller is already streaming a reply.
  select * into existing_decision from atum.andy_canary_memory_decisions candidate_decision
  where candidate_decision.job_id = job.id and candidate_decision.attempt = job.attempts;
  if existing_decision.job_id is not null then
    select installation.* into target_installation from atum.app_installations installation
    where installation.id = job.identity_installation_id
      and installation.subject_id = job.identity_subject_id
      and installation.app_id = job.app_id and installation.user_id = job.user_id
      and installation.status = 'active';
    select * into target_subject from atum.app_subjects subject
    where subject.id = job.identity_subject_id and subject.app_id = job.app_id
      and subject.user_id = job.user_id and subject.status = 'active';
    if target_installation.id is null or target_subject.id is null then
      raise exception 'andy_installation_revoked' using errcode = '42501';
    end if;
    if jsonb_typeof(job.context_snapshot -> 'andy_provider_memory') <> 'object' then
      raise exception 'andy_context_snapshot_missing' using errcode = '55000';
    end if;
    return jsonb_build_object(
      'subject_id', target_subject.subject_token,
      'installation_id', target_installation.id,
      'memory', job.context_snapshot -> 'andy_provider_memory'
    );
  end if;

  if job.invocation_app_version_id is null or not exists (
    select 1 from atum.app_versions version_entry
    where version_entry.id = job.invocation_app_version_id
      and version_entry.app_id = job.app_id
      and version_entry.status = 'approved'
      and version_entry.conformance_status = 'passed'
  ) then raise exception 'andy_version_unavailable' using errcode = '55000'; end if;

  perform pg_advisory_xact_lock(hashtextextended(
    'atum.identity:' || job.app_id::text || ':' || job.user_id::text, 0
  ));
  select * into target_subject from atum.app_subjects subject
  where subject.app_id = job.app_id and subject.user_id = job.user_id
    and subject.status = 'active' and subject.is_primary
  for update;
  if target_subject.id is null then
    insert into atum.app_subjects (app_id, user_id, subject_token)
    values (job.app_id, job.user_id, atum.new_pairwise_subject_token())
    returning * into target_subject;
    perform atum.record_app_identity_event(
      job.app_id, job.invocation_app_version_id, job.user_id, null, target_subject.id, null,
      'subject_created', 'andy-canary-subject:' || target_subject.id::text, '{}'::jsonb
    );
  end if;

  select * into target_installation from atum.app_installations installation
  where installation.subject_id = target_subject.id
    and installation.status in ('active', 'revoked')
  for update;
  if target_installation.status = 'revoked' then
    raise exception 'andy_installation_revoked' using errcode = '42501';
  end if;
  if target_installation.id is null then
    insert into atum.app_installations (app_id, user_id, subject_id)
    values (job.app_id, job.user_id, target_subject.id)
    returning * into target_installation;
    perform atum.record_app_identity_event(
      job.app_id, job.invocation_app_version_id, job.user_id, target_installation.id,
      target_subject.id, null, 'installation_created',
      'andy-canary-installation:' || target_installation.id::text, '{}'::jsonb
    );
  end if;

  if job.identity_installation_id is null then
    update atum.specialist_turn_jobs current_job
    set identity_installation_id = target_installation.id,
        identity_subject_id = target_subject.id,
        updated_at = now()
    where current_job.id = job.id;
  elsif job.identity_installation_id <> target_installation.id
     or job.identity_subject_id <> target_subject.id then
    raise exception 'andy_identity_changed' using errcode = '55000';
  end if;

  select count(*), coalesce(jsonb_object_agg(grant_entry.category::text, grant_entry.grant_version), '{}'::jsonb)
  into grant_count, authority_versions from atum.app_memory_grants grant_entry
  where grant_entry.user_id = job.user_id and grant_entry.app_id = job.app_id
    and grant_entry.category in ('life_event', 'relationship', 'concern', 'health')
    and grant_entry.revoked_at is null
    and (grant_entry.expires_at is null or grant_entry.expires_at > now())
    and ((grant_entry.installation_id is null and grant_entry.subject_id is null)
      or (grant_entry.installation_id = target_installation.id
        and grant_entry.subject_id = target_subject.id))
    and (grant_entry.category not in ('health', 'concern')
      or grant_entry.sensitivity_ceiling = 'sensitive');

  if grant_count = 4 then
    for memory_row in
      select memory.id, memory.content, memory.category, memory.sensitivity,
        memory.source_specialist, memory.source_kind, memory.source_date,
        grant_entry.grant_version
      from atum.memory_entries memory
      join atum.app_memory_grants grant_entry
        on grant_entry.user_id = memory.user_id
       and grant_entry.app_id = job.app_id
       and grant_entry.category = memory.category
       and grant_entry.revoked_at is null
       and (grant_entry.expires_at is null or grant_entry.expires_at > now())
       and ((grant_entry.installation_id is null and grant_entry.subject_id is null)
         or (grant_entry.installation_id = target_installation.id
           and grant_entry.subject_id = target_subject.id))
       and (memory.sensitivity = 'normal' or grant_entry.sensitivity_ceiling = 'sensitive')
      where memory.user_id = job.user_id
        and memory.source_app_id <> job.app_id
        and memory.category in ('life_event', 'relationship', 'concern', 'health')
      order by memory.created_at desc, memory.id desc
      for share of memory, grant_entry
    loop
      exit when jsonb_array_length(memory_entries) >= 8;
      candidate := jsonb_build_object(
        'entry_id', memory_row.id, 'content', memory_row.content,
        'category', memory_row.category, 'sensitivity', memory_row.sensitivity,
        'source', jsonb_build_object('specialist', memory_row.source_specialist,
          'kind', memory_row.source_kind, 'date', memory_row.source_date),
        'grant_version', memory_row.grant_version
      );
      if octet_length(convert_to((memory_entries || jsonb_build_array(candidate))::text, 'UTF8')) <= 16384 then
        memory_entries := memory_entries || jsonb_build_array(candidate);
        memory_snapshot := memory_snapshot || jsonb_build_array(jsonb_build_object(
          'entry_id', memory_row.id, 'category', memory_row.category,
          'grant_version', memory_row.grant_version
        ));
        selected_ids := array_append(selected_ids, memory_row.id);
        selected_versions := array_append(selected_versions, memory_row.grant_version);
        insert into atum.memory_accesses (
          user_id, entry_id, source_app_id, target_app_id, category, turn_id, job_id,
          grant_version, target_installation_id, target_subject_id, target_app_version_id
        ) values (
          job.user_id, memory_row.id,
          (select source_app_id from atum.memory_entries where id = memory_row.id),
          job.app_id, memory_row.category, job.source_message_id, job.id,
          memory_row.grant_version, target_installation.id, target_subject.id,
          job.invocation_app_version_id
        ) on conflict (entry_id, target_app_id, turn_id) do nothing;
      end if;
    end loop;
    outcome_value := case when jsonb_array_length(memory_entries) > 0
      then 'supplied' else 'granted_empty' end;
  elsif exists (
    select 1 from atum.app_memory_grants grant_entry
    where grant_entry.user_id = job.user_id and grant_entry.app_id = job.app_id
      and grant_entry.category in ('life_event', 'relationship', 'concern', 'health')
      and grant_entry.revoked_at is not null
  ) then outcome_value := 'revoked';
  else outcome_value := 'not_authorized';
  end if;

  insert into atum.andy_canary_memory_decisions (
    job_id, attempt, turn_id, app_id, outcome, attempted,
    selected_entry_ids, grant_versions, authority_grant_versions
  ) values (
    job.id, job.attempts, job.source_message_id, job.app_id, outcome_value, true,
    selected_ids, selected_versions, authority_versions
  ) on conflict (job_id, attempt) do update set
    outcome = excluded.outcome, attempted = excluded.attempted,
    selected_entry_ids = excluded.selected_entry_ids,
    grant_versions = excluded.grant_versions,
    authority_grant_versions = excluded.authority_grant_versions,
    recorded_at = now(), finalized_at = null;

  update atum.specialist_turn_jobs current_job set context_snapshot =
    coalesce(current_job.context_snapshot, '{}'::jsonb) || jsonb_build_object(
      'memory', memory_snapshot,
      'andy_canary_attempt', job.attempts,
      'andy_provider_memory', jsonb_build_object(
        'state', case when outcome_value = 'supplied' then 'supplied' else 'not_supplied' end,
        'context_id', job.id,
        'entries', memory_entries
      )
    ), updated_at = now()
  where current_job.id = job.id;

  return jsonb_build_object(
    'subject_id', target_subject.subject_token,
    'installation_id', target_installation.id,
    'memory', jsonb_build_object(
      'state', case when outcome_value = 'supplied' then 'supplied' else 'not_supplied' end,
      'context_id', job.id,
      'entries', memory_entries
    )
  );
end;
$$;

-- Finalize only while the exact selected authority remains current. The
-- canonical reply transaction remains the existing six-argument finalizer.
create function atum.persist_andy_canary_turn_reply(
  target_job_id uuid,
  target_lease_token uuid,
  target_reply_id uuid,
  reply_text text,
  resource_refs jsonb default '[]'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  job atum.specialist_turn_jobs%rowtype;
  decision atum.andy_canary_memory_decisions%rowtype;
  memory_item jsonb;
  current_authority_versions jsonb;
begin
  select * into job from atum.specialist_turn_jobs candidate
  where candidate.id = target_job_id and candidate.status = 'processing'
    and candidate.lease_token = target_lease_token
    and candidate.lease_expires_at > now() and candidate.specialist = 'andy'
  for update;
  if job.id is null then return null; end if;
  select * into decision from atum.andy_canary_memory_decisions candidate
  where candidate.job_id = job.id and candidate.attempt = job.attempts
  for update;
  if decision.job_id is null then raise exception 'andy_memory_decision_missing' using errcode = '55000'; end if;

  select coalesce(jsonb_object_agg(grant_entry.category::text, grant_entry.grant_version), '{}'::jsonb)
  into current_authority_versions from atum.app_memory_grants grant_entry
  where grant_entry.user_id = job.user_id and grant_entry.app_id = job.app_id
    and grant_entry.category in ('life_event', 'relationship', 'concern', 'health')
    and grant_entry.revoked_at is null
    and (grant_entry.expires_at is null or grant_entry.expires_at > now())
    and ((grant_entry.installation_id is null and grant_entry.subject_id is null)
      or (grant_entry.installation_id = job.identity_installation_id
        and grant_entry.subject_id = job.identity_subject_id))
    and (grant_entry.category not in ('health', 'concern')
      or grant_entry.sensitivity_ceiling = 'sensitive');
  if cardinality(decision.selected_entry_ids) > 0
     and current_authority_versions is distinct from decision.authority_grant_versions then
    decision.outcome := 'changed_during_turn';
  end if;

  if not exists (
    select 1 from atum.app_installations installation
    join atum.app_subjects subject on subject.id = installation.subject_id
    where installation.id = job.identity_installation_id
      and installation.subject_id = job.identity_subject_id
      and installation.app_id = job.app_id and installation.user_id = job.user_id
      and installation.status = 'active' and subject.status = 'active'
  ) then
    decision.outcome := 'changed_during_turn';
  end if;

  if decision.outcome = 'supplied' then
    for memory_item in select value from jsonb_array_elements(job.context_snapshot -> 'memory') loop
      if not exists (
        select 1 from atum.memory_entries memory
        join atum.app_memory_grants grant_entry
          on grant_entry.user_id = memory.user_id
         and grant_entry.app_id = job.app_id
         and grant_entry.category = memory.category
        where memory.id = (memory_item ->> 'entry_id')::uuid
          and memory.user_id = job.user_id
          and grant_entry.revoked_at is null
          and (grant_entry.expires_at is null or grant_entry.expires_at > now())
          and ((grant_entry.installation_id is null and grant_entry.subject_id is null)
            or (grant_entry.installation_id = job.identity_installation_id
              and grant_entry.subject_id = job.identity_subject_id))
          and grant_entry.grant_version = (memory_item ->> 'grant_version')::integer
          and (memory.sensitivity = 'normal' or grant_entry.sensitivity_ceiling = 'sensitive')
      ) then decision.outcome := 'changed_during_turn'; exit; end if;
    end loop;
  end if;

  if decision.outcome = 'changed_during_turn' then
    update atum.andy_canary_memory_decisions
    set outcome = case when cardinality(selected_entry_ids) > 0 then 'changed_during_turn' else outcome end,
        finalized_at = now()
    where job_id = job.id and attempt = job.attempts;
    update atum.specialist_turn_jobs set status = 'failed', lease_token = null,
      lease_expires_at = null, last_error_code = 'changed_during_turn', updated_at = now()
    where id = job.id;
    update atum.messages message set metadata = jsonb_set(
      message.metadata, '{specialist_dispatch}',
      (message.metadata -> 'specialist_dispatch') || jsonb_build_object(
        'state', 'failed', 'attempt', job.attempts, 'error_code', 'changed_during_turn'
      ), true
    ) where message.id = job.source_message_id;
    return jsonb_build_object('state', 'cancelled', 'reason', 'changed_during_turn');
  end if;

  update atum.andy_canary_memory_decisions set finalized_at = now()
  where job_id = job.id and attempt = job.attempts;
  return atum.persist_specialist_turn_reply(
    target_job_id, target_lease_token, target_reply_id, reply_text, null, resource_refs
  );
end;
$$;

-- The shell cohort is server configuration rather than database state. This
-- narrow authority lets the shell fence a job when that configuration changes
-- between preparation and commit, without accepting an arbitrary error code.
create function atum.cancel_andy_canary_turn(
  target_job_id uuid,
  target_lease_token uuid
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  job atum.specialist_turn_jobs%rowtype;
begin
  select * into job from atum.specialist_turn_jobs candidate
  where candidate.id = target_job_id and candidate.status = 'processing'
    and candidate.lease_token = target_lease_token and candidate.specialist = 'andy'
  for update;
  if job.id is null then return false; end if;
  update atum.andy_canary_memory_decisions
  set outcome = case when cardinality(selected_entry_ids) > 0 then 'changed_during_turn' else outcome end,
      finalized_at = now()
  where job_id = job.id and attempt = job.attempts;
  update atum.specialist_turn_jobs set status = 'failed', lease_token = null,
    lease_expires_at = null, last_error_code = 'changed_during_turn', updated_at = now()
  where id = job.id;
  update atum.messages message set metadata = jsonb_set(
    message.metadata, '{specialist_dispatch}',
    (message.metadata -> 'specialist_dispatch') || jsonb_build_object(
      'state', 'failed', 'attempt', job.attempts, 'error_code', 'changed_during_turn'
    ), true
  ) where message.id = job.source_message_id;
  return true;
end;
$$;

revoke all on function atum.load_andy_canary_turn_context(uuid, uuid)
  from public, anon, authenticated;
revoke all on function atum.persist_andy_canary_turn_reply(uuid, uuid, uuid, text, jsonb)
  from public, anon, authenticated;
revoke all on function atum.cancel_andy_canary_turn(uuid, uuid)
  from public, anon, authenticated;
grant execute on function atum.load_andy_canary_turn_context(uuid, uuid) to service_role;
grant execute on function atum.persist_andy_canary_turn_reply(uuid, uuid, uuid, text, jsonb) to service_role;
grant execute on function atum.cancel_andy_canary_turn(uuid, uuid) to service_role;

do $$
begin
  if exists (select 1 from atum.andy_canary_memory_decisions)
     or exists (select 1 from atum.specialist_turn_jobs where specialist = 'andy'
       and identity_installation_id is not null) then
    raise exception 'p4a_migration_must_seed_no_canary_state';
  end if;
end;
$$;
