-- Registered-app bounded turn memory.  The earlier Andy authority remains
-- immutable and its decision table remains the one content-free ledger.  This
-- additive seam deliberately requires the linked identity already accepted by
-- 0112; it never resolves, creates, reactivates, or substitutes an account.

alter table atum.andy_canary_memory_decisions
  add column context_policy text not null default 'owner_only'
    check (context_policy = 'owner_only'),
  add column allowed_categories atum.memory_category[] not null default '{}'::atum.memory_category[]
    check (cardinality(allowed_categories) <= 8);

comment on column atum.andy_canary_memory_decisions.context_policy is
  'Every bounded private-memory decision is owner_only. Shared rooms cannot load this authority.';

comment on column atum.andy_canary_memory_decisions.allowed_categories is
  'Exact reviewed category restriction accepted for this attempt; never an owner grant or provider-selected authority.';

comment on table atum.andy_canary_memory_decisions is
  'Host-only, content-free truth for bounded registered-app private-memory attempts. Never serialized to a provider.';

create function atum.load_app_memory_turn_context(
  target_job_id uuid,
  target_lease_token uuid,
  target_allowed_categories text[]
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  connection jsonb;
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
  allowed_categories atum.memory_category[];
  grant_count integer;
  outcome_value text;
begin
  if target_allowed_categories is null
     or cardinality(target_allowed_categories) > 8
     or array_position(target_allowed_categories, null) is not null then
    raise exception 'invalid_app_memory_categories' using errcode = '22023';
  end if;
  begin
    select coalesce(array_agg(category order by category), '{}'::atum.memory_category[])
    into allowed_categories
    from (
      select distinct category
      from unnest(target_allowed_categories) value
      cross join lateral (select value::atum.memory_category as category) cast_value
    ) categories;
  exception when invalid_text_representation then
    raise exception 'invalid_app_memory_categories' using errcode = '22023';
  end;
  if cardinality(allowed_categories) <> cardinality(target_allowed_categories) then
    raise exception 'invalid_app_memory_categories' using errcode = '22023';
  end if;

  -- 0112 is the only identity/link resolver. It returns an unavailable state
  -- for stale leases, non-direct jobs, changed epochs, or unready links.
  connection := atum.prepare_app_connection_turn(target_job_id, target_lease_token);
  if connection ->> 'state' is distinct from 'linked'
     or connection ->> 'available' is distinct from 'true'
     or connection ->> 'readiness' is distinct from 'ready' then
    return null;
  end if;

  select * into job
  from atum.specialist_turn_jobs candidate_job
  where candidate_job.id = target_job_id
    and candidate_job.status = 'processing'
    and candidate_job.lease_token = target_lease_token
    and candidate_job.lease_expires_at > now()
    and not atum.is_group_conversation(candidate_job.conversation_id)
  for update;
  if job.id is null
     or job.identity_installation_id is null
     or job.identity_subject_id is null
     or job.identity_link_epoch is null then
    return null;
  end if;

  if not exists (
    select 1
    from atum.apps app
    join atum.app_versions version_entry
      on version_entry.id = job.invocation_app_version_id
     and version_entry.app_id = app.id
    where app.id = job.app_id
      and app.status = 'active'
      and app.active_version_id = version_entry.id
      and version_entry.status = 'approved'
      and version_entry.conformance_status = 'passed'
  ) then
    raise exception 'app_memory_version_unavailable' using errcode = '55000';
  end if;

  select * into target_installation
  from atum.app_installations installation
  where installation.id = job.identity_installation_id
    and installation.subject_id = job.identity_subject_id
    and installation.app_id = job.app_id
    and installation.user_id = job.user_id
    and installation.status = 'active';
  select * into target_subject
  from atum.app_subjects subject
  where subject.id = job.identity_subject_id
    and subject.app_id = job.app_id
    and subject.user_id = job.user_id
    and subject.status = 'active'
    and subject.is_primary;
  if target_installation.id is null or target_subject.id is null then
    return null;
  end if;

  -- Duplicate delivery returns precisely the frozen context; it cannot select
  -- newly written entries under the same leased attempt.
  select * into existing_decision
  from atum.andy_canary_memory_decisions candidate_decision
  where candidate_decision.job_id = job.id
    and candidate_decision.attempt = job.attempts;
  if existing_decision.job_id is not null then
    if existing_decision.allowed_categories is distinct from allowed_categories
       or coalesce(job.context_snapshot -> 'app_memory_categories', 'null'::jsonb)
         is distinct from to_jsonb(allowed_categories) then
      raise exception 'app_memory_categories_changed' using errcode = '55000';
    end if;
    if jsonb_typeof(job.context_snapshot -> 'provider_memory') <> 'object' then
      raise exception 'app_memory_context_snapshot_missing' using errcode = '55000';
    end if;
    return jsonb_build_object(
      'subject_id', target_subject.subject_token,
      'installation_id', target_installation.id,
      'memory', job.context_snapshot -> 'provider_memory'
    );
  end if;

  select count(*), coalesce(
    jsonb_object_agg(grant_entry.category::text, grant_entry.grant_version),
    '{}'::jsonb
  ) into grant_count, authority_versions
  from atum.app_memory_grants grant_entry
  where grant_entry.user_id = job.user_id
    and grant_entry.app_id = job.app_id
    and grant_entry.category = any(allowed_categories)
    and grant_entry.revoked_at is null
    and (grant_entry.expires_at is null or grant_entry.expires_at > now())
    and ((grant_entry.installation_id is null and grant_entry.subject_id is null)
      or (grant_entry.installation_id = target_installation.id
        and grant_entry.subject_id = target_subject.id));

  -- A declaration is a bounded, reviewed all-category request. A partial
  -- consent never silently widens or narrows that declaration: it supplies no
  -- private context until the owner has granted every requested category.
  if cardinality(allowed_categories) > 0
     and grant_count = cardinality(allowed_categories) then
    for memory_row in
      select memory.id, memory.content, memory.category, memory.sensitivity,
        memory.source_specialist, memory.source_kind, memory.source_date,
        grant_entry.grant_version
      from atum.memory_entries memory
      join atum.app_memory_grants grant_entry
        on grant_entry.user_id = memory.user_id
       and grant_entry.app_id = job.app_id
       and grant_entry.category = memory.category
       and grant_entry.category = any(allowed_categories)
       and grant_entry.revoked_at is null
       and (grant_entry.expires_at is null or grant_entry.expires_at > now())
       and ((grant_entry.installation_id is null and grant_entry.subject_id is null)
         or (grant_entry.installation_id = target_installation.id
           and grant_entry.subject_id = target_subject.id))
       and (memory.sensitivity = 'normal'
         or grant_entry.sensitivity_ceiling = 'sensitive')
      where memory.user_id = job.user_id
        and memory.source_app_id <> job.app_id
      order by memory.created_at desc, memory.id desc
      for share of memory, grant_entry
    loop
      exit when jsonb_array_length(memory_entries) >= 8;
      candidate := jsonb_build_object(
        'entry_id', memory_row.id,
        'content', memory_row.content,
        'category', memory_row.category,
        'sensitivity', memory_row.sensitivity,
        'source', jsonb_build_object(
          'specialist', memory_row.source_specialist,
          'kind', memory_row.source_kind,
          'date', memory_row.source_date
        ),
        'grant_version', memory_row.grant_version
      );
      if octet_length(convert_to(
        (memory_entries || jsonb_build_array(candidate))::text, 'UTF8'
      )) <= 16384 then
        memory_entries := memory_entries || jsonb_build_array(candidate);
        memory_snapshot := memory_snapshot || jsonb_build_array(jsonb_build_object(
          'entry_id', memory_row.id,
          'category', memory_row.category,
          'grant_version', memory_row.grant_version
        ));
        selected_ids := array_append(selected_ids, memory_row.id);
        selected_versions := array_append(selected_versions, memory_row.grant_version);
        insert into atum.memory_accesses (
          user_id, entry_id, source_app_id, target_app_id, category, turn_id,
          job_id, grant_version, target_installation_id, target_subject_id,
          target_app_version_id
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
  elsif cardinality(allowed_categories) > 0 and exists (
    select 1 from atum.app_memory_grants grant_entry
    where grant_entry.user_id = job.user_id
      and grant_entry.app_id = job.app_id
      and grant_entry.category = any(allowed_categories)
      and grant_entry.revoked_at is not null
  ) then
    outcome_value := 'revoked';
  else
    outcome_value := 'not_authorized';
  end if;

  insert into atum.andy_canary_memory_decisions (
    job_id, attempt, turn_id, app_id, outcome, attempted,
    selected_entry_ids, grant_versions, authority_grant_versions, context_policy,
    allowed_categories
  ) values (
    job.id, job.attempts, job.source_message_id, job.app_id, outcome_value, true,
    selected_ids, selected_versions, authority_versions, 'owner_only', allowed_categories
  );

  update atum.specialist_turn_jobs current_job
  set context_snapshot = coalesce(current_job.context_snapshot, '{}'::jsonb)
    || jsonb_build_object(
      'memory', memory_snapshot,
      'app_memory_attempt', job.attempts,
      'app_memory_categories', to_jsonb(allowed_categories),
      'provider_memory', jsonb_build_object(
        'state', case when outcome_value = 'supplied' then 'supplied' else 'not_supplied' end,
        'context_id', job.id,
        'entries', memory_entries
      )
    ),
    updated_at = now()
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

create function atum.cancel_app_memory_turn(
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
  select * into job
  from atum.specialist_turn_jobs candidate
  where candidate.id = target_job_id
    and candidate.status = 'processing'
    and candidate.lease_token = target_lease_token
    and candidate.lease_expires_at > now()
    and not atum.is_group_conversation(candidate.conversation_id)
  for update;
  if job.id is null then return false; end if;

  update atum.andy_canary_memory_decisions
  set outcome = case when cardinality(selected_entry_ids) > 0
      then 'changed_during_turn' else outcome end,
    finalized_at = now()
  where job_id = job.id and attempt = job.attempts;

  update atum.specialist_turn_jobs
  set status = 'failed', lease_token = null, lease_expires_at = null,
      last_error_code = 'changed_during_turn', updated_at = now()
  where id = job.id;
  update atum.messages message
  set metadata = jsonb_set(
    message.metadata, '{specialist_dispatch}',
    (message.metadata -> 'specialist_dispatch') || jsonb_build_object(
      'state', 'failed', 'attempt', job.attempts,
      'error_code', 'changed_during_turn'
    ), true
  ) where message.id = job.source_message_id;
  return true;
end;
$$;

create function atum.persist_app_memory_turn_reply(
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
  connection jsonb;
  job atum.specialist_turn_jobs%rowtype;
  decision atum.andy_canary_memory_decisions%rowtype;
  memory_item jsonb;
  current_authority_versions jsonb;
  finalization jsonb;
  render_projection jsonb;
begin
  connection := atum.prepare_app_connection_turn(target_job_id, target_lease_token);
  if connection ->> 'state' is distinct from 'linked'
     or connection ->> 'available' is distinct from 'true'
     or connection ->> 'readiness' is distinct from 'ready' then
    if atum.cancel_app_memory_turn(target_job_id, target_lease_token) then
      return jsonb_build_object('state', 'cancelled', 'reason', 'changed_during_turn');
    end if;
    return null;
  end if;

  select * into job
  from atum.specialist_turn_jobs candidate
  where candidate.id = target_job_id
    and candidate.status = 'processing'
    and candidate.lease_token = target_lease_token
    and candidate.lease_expires_at > now()
    and not atum.is_group_conversation(candidate.conversation_id)
  for update;
  if job.id is null then return null; end if;
  select * into decision
  from atum.andy_canary_memory_decisions candidate
  where candidate.job_id = job.id and candidate.attempt = job.attempts
  for update;
  if decision.job_id is null then
    raise exception 'app_memory_decision_missing' using errcode = '55000';
  end if;

  select coalesce(
    jsonb_object_agg(grant_entry.category::text, grant_entry.grant_version),
    '{}'::jsonb
  ) into current_authority_versions
  from atum.app_memory_grants grant_entry
  where grant_entry.user_id = job.user_id
    and grant_entry.app_id = job.app_id
    and grant_entry.category = any(decision.allowed_categories)
    and grant_entry.revoked_at is null
    and (grant_entry.expires_at is null or grant_entry.expires_at > now())
    and ((grant_entry.installation_id is null and grant_entry.subject_id is null)
      or (grant_entry.installation_id = job.identity_installation_id
        and grant_entry.subject_id = job.identity_subject_id));
  if cardinality(decision.selected_entry_ids) > 0
     and current_authority_versions is distinct from decision.authority_grant_versions then
    decision.outcome := 'changed_during_turn';
  end if;

  if not exists (
    select 1
    from atum.app_installations installation
    join atum.app_subjects subject on subject.id = installation.subject_id
    where installation.id = job.identity_installation_id
      and installation.subject_id = job.identity_subject_id
      and installation.app_id = job.app_id
      and installation.user_id = job.user_id
      and installation.status = 'active'
      and subject.status = 'active'
      and subject.is_primary
  ) then
    decision.outcome := 'changed_during_turn';
  end if;

  if decision.outcome = 'supplied' then
    for memory_item in
      select value from jsonb_array_elements(
        coalesce(job.context_snapshot -> 'memory', '[]'::jsonb)
      )
    loop
      if not exists (
        select 1
        from atum.memory_entries memory
        join atum.app_memory_grants grant_entry
          on grant_entry.user_id = memory.user_id
         and grant_entry.app_id = job.app_id
         and grant_entry.category = memory.category
          and grant_entry.category = any(decision.allowed_categories)
        where memory.id = (memory_item ->> 'entry_id')::uuid
          and memory.user_id = job.user_id
          and grant_entry.revoked_at is null
          and (grant_entry.expires_at is null or grant_entry.expires_at > now())
          and ((grant_entry.installation_id is null and grant_entry.subject_id is null)
            or (grant_entry.installation_id = job.identity_installation_id
              and grant_entry.subject_id = job.identity_subject_id))
          and grant_entry.grant_version = (memory_item ->> 'grant_version')::integer
          and (memory.sensitivity = 'normal'
            or grant_entry.sensitivity_ceiling = 'sensitive')
      ) then
        decision.outcome := 'changed_during_turn';
        exit;
      end if;
    end loop;
  end if;

  if decision.outcome = 'changed_during_turn' then
    perform atum.cancel_app_memory_turn(target_job_id, target_lease_token);
    return jsonb_build_object('state', 'cancelled', 'reason', 'changed_during_turn');
  end if;

  update atum.andy_canary_memory_decisions
  set finalized_at = now()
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
    update atum.messages message
    set metadata = coalesce(message.metadata, '{}'::jsonb)
      || jsonb_build_object('provider_memory', render_projection)
    where message.id = (finalization ->> 'reply_id')::uuid
      and message.conversation_id = job.conversation_id
      and message.sender_type = 'specialist'
      and message.sender_id = job.specialist
      and (not (coalesce(message.metadata, '{}'::jsonb) ? 'provider_memory')
        or message.metadata -> 'provider_memory' = render_projection);
    if not found then
      raise exception 'app_memory_reply_projection_missing' using errcode = '55000';
    end if;
  end if;
  return finalization;
end;
$$;

revoke all on function atum.load_app_memory_turn_context(uuid, uuid, text[])
  from public, anon, authenticated;
revoke all on function atum.persist_app_memory_turn_reply(uuid, uuid, uuid, text, jsonb)
  from public, anon, authenticated;
revoke all on function atum.cancel_app_memory_turn(uuid, uuid)
  from public, anon, authenticated;
grant execute on function atum.load_app_memory_turn_context(uuid, uuid, text[]) to service_role;
grant execute on function atum.persist_app_memory_turn_reply(uuid, uuid, uuid, text, jsonb) to service_role;
grant execute on function atum.cancel_app_memory_turn(uuid, uuid) to service_role;

-- Keep the historical RPC names as thin compatibility adapters. Only a
-- genuinely in-flight pre-0116 snapshot remains on the renamed legacy body;
-- every fresh Andy invocation follows the generic, static four-category
-- declaration above. This avoids a second decision ledger while preserving a
-- reply already prepared under the historical snapshot shape.
alter function atum.load_andy_canary_turn_context(uuid, uuid)
  rename to load_legacy_andy_canary_turn_context;
alter function atum.persist_andy_canary_turn_reply(uuid, uuid, uuid, text, jsonb)
  rename to persist_legacy_andy_canary_turn_reply;
alter function atum.cancel_andy_canary_turn(uuid, uuid)
  rename to cancel_legacy_andy_canary_turn;

revoke all on function atum.load_legacy_andy_canary_turn_context(uuid, uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum.persist_legacy_andy_canary_turn_reply(uuid, uuid, uuid, text, jsonb)
  from public, anon, authenticated, service_role;
revoke all on function atum.cancel_legacy_andy_canary_turn(uuid, uuid)
  from public, anon, authenticated, service_role;

create function atum.load_andy_canary_turn_context(
  target_job_id uuid,
  target_lease_token uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  if exists (
    select 1
    from atum.andy_canary_memory_decisions decision
    join atum.specialist_turn_jobs job on job.id = decision.job_id
    where decision.job_id = target_job_id
      and decision.attempt = job.attempts
      and decision.allowed_categories = '{}'::atum.memory_category[]
      and jsonb_typeof(job.context_snapshot -> 'andy_provider_memory') = 'object'
  ) then
    return atum.load_legacy_andy_canary_turn_context(target_job_id, target_lease_token);
  end if;
  return atum.load_app_memory_turn_context(
    target_job_id, target_lease_token,
    array['life_event', 'relationship', 'concern', 'health']::text[]
  );
end;
$$;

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
  finalization jsonb;
  decision atum.andy_canary_memory_decisions%rowtype;
  projection jsonb;
begin
  if exists (
    select 1
    from atum.andy_canary_memory_decisions candidate
    join atum.specialist_turn_jobs job on job.id = candidate.job_id
    where candidate.job_id = target_job_id
      and candidate.attempt = job.attempts
      and candidate.allowed_categories = '{}'::atum.memory_category[]
      and jsonb_typeof(job.context_snapshot -> 'andy_provider_memory') = 'object'
  ) then
    return atum.persist_legacy_andy_canary_turn_reply(
      target_job_id, target_lease_token, target_reply_id, reply_text, resource_refs
    );
  end if;
  finalization := atum.persist_app_memory_turn_reply(
    target_job_id, target_lease_token, target_reply_id, reply_text, resource_refs
  );
  if finalization ->> 'state' = 'completed' then
    select * into decision from atum.andy_canary_memory_decisions
    where job_id = target_job_id
      and attempt = (select attempts from atum.specialist_turn_jobs where id = target_job_id);
    projection := jsonb_build_object(
      'v', 1, 'outcome', decision.outcome, 'used', decision.outcome = 'supplied'
    );
    update atum.messages message
    set metadata = coalesce(message.metadata, '{}'::jsonb)
      || jsonb_build_object('andy_memory', projection)
    where message.id = (finalization ->> 'reply_id')::uuid
      and (not (coalesce(message.metadata, '{}'::jsonb) ? 'andy_memory')
        or message.metadata -> 'andy_memory' = projection);
    if not found then
      raise exception 'andy_reply_projection_missing' using errcode = '55000';
    end if;
  end if;
  return finalization;
end;
$$;

create function atum.cancel_andy_canary_turn(
  target_job_id uuid,
  target_lease_token uuid
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  if exists (
    select 1
    from atum.andy_canary_memory_decisions candidate
    join atum.specialist_turn_jobs job on job.id = candidate.job_id
    where candidate.job_id = target_job_id
      and candidate.attempt = job.attempts
      and candidate.allowed_categories = '{}'::atum.memory_category[]
      and jsonb_typeof(job.context_snapshot -> 'andy_provider_memory') = 'object'
  ) then
    return atum.cancel_legacy_andy_canary_turn(target_job_id, target_lease_token);
  end if;
  return atum.cancel_app_memory_turn(target_job_id, target_lease_token);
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

-- Extend the existing content-free desktop projection, preserving all other keys.
create or replace function atum.desktop_message_metadata_json(source jsonb)
returns jsonb language sql immutable set search_path='' as $$
  select nullif(coalesce(atum.desktop_message_metadata_0100_json(source),'{}'::jsonb)
    || case when jsonb_typeof(source->'provider_memory')='object'
      then jsonb_build_object('provider_memory',(select coalesce(jsonb_object_agg(key,value),'{}'::jsonb)
        from jsonb_each(source->'provider_memory') where key in ('v','outcome','used')
          and jsonb_typeof(value) in ('number','string','boolean')))
      else '{}'::jsonb end
    || case when jsonb_typeof(source->'participant')='object'
      and source->'participant'->>'kind' in ('user','assistant','app')
      and source->'participant'->>'id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      and jsonb_typeof(source->'participant'->'display_name')='string'
      and char_length(btrim(source->'participant'->>'display_name')) between 1 and 256
      and (source->'participant'->>'kind'='user' or source->'participant'->>'owner_user_id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
    then jsonb_build_object('participant',(select coalesce(jsonb_object_agg(key,value),'{}'::jsonb)
      from jsonb_each(source->'participant') where jsonb_typeof(value)='string'
        and ((key in ('kind','id','display_name') and char_length(value#>>'{}')<=256)
          or (key in ('owner_user_id','owner_display_name') and source->'participant'->>'kind'<>'user' and char_length(value#>>'{}') between 1 and 256)
          or (key='avatar_url' and char_length(value#>>'{}')<=2048 and value#>>'{}' ~ '^https://[^/@]+(/|$)'))))
    else '{}'::jsonb end,'{}'::jsonb);
$$;
