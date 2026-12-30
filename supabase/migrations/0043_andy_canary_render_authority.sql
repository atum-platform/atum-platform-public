-- P4A repair: expose only the host-owned, content-free memory outcome needed by
-- the shell. 0042 is already merged and may have been replayed, so this is a
-- forward replacement rather than an amendment to executable history.

create or replace function atum.persist_andy_canary_turn_reply(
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
  finalization jsonb;
  render_projection jsonb;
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
  finalization := atum.persist_specialist_turn_reply(
    target_job_id, target_lease_token, target_reply_id, reply_text, null, resource_refs
  );
  if finalization ->> 'state' = 'completed' then
    render_projection := jsonb_build_object(
      'v', 1,
      'outcome', decision.outcome,
      'used', decision.outcome = 'supplied'
    );
    update atum.messages message set metadata = coalesce(message.metadata, '{}'::jsonb)
      || jsonb_build_object('andy_memory', render_projection)
    where message.id = (finalization ->> 'reply_id')::uuid
      and message.conversation_id = job.conversation_id
      and message.sender_type = 'specialist'
      and message.sender_id = 'andy'
      and (not (coalesce(message.metadata, '{}'::jsonb) ? 'andy_memory')
        or message.metadata -> 'andy_memory' = render_projection);
    if not found then raise exception 'andy_reply_projection_missing' using errcode = '55000'; end if;
  end if;
  return finalization;
end;
$$;
