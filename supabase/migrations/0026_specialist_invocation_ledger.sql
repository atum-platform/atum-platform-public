-- R2 invocation ledger delta. The existing specialist_turn_jobs row remains
-- the single durable invocation, its lease_token remains the single attempt
-- fence, and the existing layered reply finalizer remains the only authority
-- that publishes a specialist reply.

-- The composite key is intentionally redundant with the id primary key: it is
-- the required target for the same-app composite foreign key added below.
alter table atum.app_versions
  add constraint app_versions_id_app_id_key unique (id, app_id);

alter table atum.specialist_turn_jobs
  add column invocation_app_version_id uuid,
  add column retry_generation integer not null default 0
    check (retry_generation between 0 and 100),
  add column supersedes_job_id uuid references atum.specialist_turn_jobs (id) on delete restrict,
  add column terminal_reply_id uuid references atum.messages (id) on delete restrict,
  add constraint specialist_turn_jobs_invocation_version_fk
    foreign key (invocation_app_version_id, app_id)
    references atum.app_versions (id, app_id) on delete restrict,
  add constraint specialist_turn_jobs_retry_lineage_check check (
    (retry_generation = 0 and supersedes_job_id is null)
    or retry_generation > 0
  ),
  add constraint specialist_turn_jobs_not_self_superseding_check check (
    supersedes_job_id is null or supersedes_job_id <> id
  );

create index specialist_turn_jobs_invocation_version_idx
  on atum.specialist_turn_jobs (invocation_app_version_id, created_at, id)
  where invocation_app_version_id is not null;

create index specialist_turn_jobs_supersedes_idx
  on atum.specialist_turn_jobs (supersedes_job_id)
  where supersedes_job_id is not null;

create unique index specialist_turn_jobs_terminal_reply_key
  on atum.specialist_turn_jobs (terminal_reply_id)
  where terminal_reply_id is not null;

comment on column atum.specialist_turn_jobs.invocation_app_version_id is
  'Approved conformant app version selected at enqueue. Null is the explicit legacy compatibility state.';
comment on column atum.specialist_turn_jobs.supersedes_job_id is
  'Reserved for a later reviewed successor-job model. R2 retries remain on the same canonical row.';
comment on column atum.specialist_turn_jobs.terminal_reply_id is
  'The one visible reply committed by the canonical fenced finalizer, when the invocation publishes one.';

-- Only pending work can be safely pinned during upgrade. Processing work may
-- already be executing under the compatibility path, while terminal work is
-- historical evidence; neither may be attributed to mutable active state.
update atum.specialist_turn_jobs job
set invocation_app_version_id = version_entry.id
from atum.apps app
join atum.app_versions version_entry
  on version_entry.id = app.active_version_id
  and version_entry.app_id = app.id
  and version_entry.status = 'approved'
  and version_entry.conformance_status = 'passed'
where job.app_id = app.id
  and job.status = 'pending'
  and job.invocation_app_version_id is null;

-- Existing completed rows used the same turn/job metadata contract. Backfill
-- only an unambiguous exact match; absent or ambiguous historical receipts stay
-- null instead of guessing.
with exact_reply as (
  select
    job.id as job_id,
    (array_agg(message.id order by message.created_at, message.id))[1] as reply_id
  from atum.specialist_turn_jobs job
  join atum.messages message
    on message.conversation_id = job.conversation_id
    and message.sender_type = 'specialist'
    and message.sender_id = job.specialist
    and message.metadata ->> 'turn_id' = job.source_message_id::text
    and message.metadata ->> 'dispatch_job_id' = job.id::text
  where job.status = 'completed'
    and job.terminal_reply_id is null
  group by job.id
  having count(*) = 1
)
update atum.specialist_turn_jobs job
set terminal_reply_id = exact_reply.reply_id
from exact_reply
where job.id = exact_reply.job_id;

create function atum.guard_specialist_turn_job_invocation()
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
    if new.invocation_app_version_id is not null then
      perform 1
      from atum.app_versions version_entry
      where version_entry.id = new.invocation_app_version_id
        and version_entry.app_id = new.app_id
        and version_entry.status = 'approved'
        and version_entry.conformance_status = 'passed'
      for share of version_entry;
      if not found then
        raise exception 'invalid_invocation_app_version' using errcode = '22023';
      end if;
    end if;
    return new;
  end if;

  if new.invocation_app_version_id is distinct from old.invocation_app_version_id then
    raise exception 'invocation_app_version_is_immutable' using errcode = '22023';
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
      select 1
      from atum.messages message
      where message.id = new.terminal_reply_id
        and message.conversation_id = new.conversation_id
        and message.sender_type = 'specialist'
        and message.sender_id = new.specialist
        and message.metadata ->> 'turn_id' = new.source_message_id::text
        and message.metadata ->> 'dispatch_job_id' = new.id::text
    ) then
      raise exception 'invalid_terminal_reply' using errcode = '22023';
    end if;
  end if;
  return new;
end;
$$;

-- Keep this guard after both upgrade backfills above: once installed, the
-- version pin is immutable and terminal receipts are accepted only at commit.
create trigger specialist_turn_jobs_guard_invocation
  before insert or update on atum.specialist_turn_jobs
  for each row execute function atum.guard_specialist_turn_job_invocation();

revoke all on function atum.guard_specialist_turn_job_invocation()
  from public, anon, authenticated, service_role;

-- Preserve the compatibility enqueue: an active app without a reviewed version
-- still receives an unpinned job. A versioned app records the exact immutable
-- version selected now, without switching the live worker to the dormant R1
-- runtime resolver.
create or replace function atum.enqueue_specialist_turn_dispatch()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  dispatch jsonb := new.metadata -> 'specialist_dispatch';
  target_app_id uuid;
  target_active_version_id uuid;
  target_app_version_id uuid;
begin
  if dispatch is null then return new; end if;

  select app.id, app.active_version_id
    into target_app_id, target_active_version_id
  from atum.apps app
  where app.slug = dispatch ->> 'specialist'
    and app.status = 'active'
  for share of app;

  if target_app_id is null then raise exception 'specialist app is not active'; end if;

  if target_active_version_id is not null then
    select version_entry.id into target_app_version_id
    from atum.app_versions version_entry
    where version_entry.id = target_active_version_id
      and version_entry.app_id = target_app_id
      and version_entry.status = 'approved'
      and version_entry.conformance_status = 'passed'
    for share of version_entry;
    if target_app_version_id is null then
      raise exception 'app_version_unavailable' using errcode = '55000';
    end if;
  end if;

  insert into atum.specialist_turn_jobs (
    id, source_message_id, conversation_id, user_id, app_id, specialist,
    invocation_app_version_id
  ) values (
    (dispatch ->> 'job_id')::uuid,
    new.id,
    new.conversation_id,
    new.sender_id::uuid,
    target_app_id,
    dispatch ->> 'specialist',
    target_app_version_id
  ) on conflict (source_message_id) do nothing;
  return new;
end;
$$;

-- A manual retry remains the same invocation row and therefore retains its
-- exact version pin. The generation records how many explicit reset cycles the
-- row has entered without weakening source-message uniqueness.
create or replace function atum.retry_specialist_turn_job(
  target_message_id uuid,
  target_specialist text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  job_id uuid;
  retry_app_id uuid;
  next_generation integer;
begin
  select app.id into retry_app_id
  from atum.specialist_turn_jobs job
  join atum.apps app on app.id = job.app_id and app.status = 'active'
  where job.source_message_id = target_message_id
    and job.specialist = lower(target_specialist)
    and job.status = 'failed'
    and job.retry_generation < 100
  for share of app;
  if retry_app_id is null then return false; end if;

  update atum.specialist_turn_jobs job
  set status = 'pending', attempts = 0, next_attempt_at = now(),
      lease_token = null, lease_expires_at = null, last_error_code = null,
      retry_generation = job.retry_generation + 1, updated_at = now()
  where job.source_message_id = target_message_id
    and job.specialist = lower(target_specialist)
    and job.app_id = retry_app_id
    and job.status = 'failed'
    and job.retry_generation < 100
  returning job.id, job.retry_generation into job_id, next_generation;
  if job_id is null then return false; end if;

  update atum.messages message
  set metadata = jsonb_set(
    message.metadata,
    '{specialist_dispatch}',
    (message.metadata -> 'specialist_dispatch') - 'error_code'
      || jsonb_build_object(
        'state', 'pending',
        'attempt', 0,
        'retry_generation', next_generation
      ),
    true
  ) where message.id = target_message_id;
  return true;
end;
$$;

-- Replace only the owner-only core finalizer. The public six-argument wrapper
-- keeps its resource-reference validation and calls this function exactly as
-- before. Memory revocation, handoff consumption, introduction creation, reply
-- publication, receipt binding, and job completion remain one transaction.
create or replace function atum.persist_specialist_turn_reply_v1(
  target_job_id uuid,
  target_lease_token uuid,
  target_reply_id uuid,
  reply_text text,
  introduction_offer jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  job atum.specialist_turn_jobs%rowtype;
  invocation_version atum.app_versions%rowtype;
  canonical_reply_id uuid;
  source_is_current boolean;
  user_is_member boolean;
  specialist_is_member boolean;
  cancellation_code text;
  memory_item jsonb;
  packet_id uuid;
  target_app atum.apps%rowtype;
  introduction_id uuid;
  reply_metadata jsonb;
begin
  select * into job from atum.specialist_turn_jobs candidate
  where candidate.id = target_job_id
    and candidate.status = 'processing'
    and candidate.lease_token = target_lease_token
    and candidate.lease_expires_at > now()
  for update;
  if job.id is null then return null; end if;

  select exists (
    select 1 from atum.messages source_message
    where source_message.id = job.source_message_id
      and source_message.conversation_id = job.conversation_id
      and source_message.sender_type = 'user'
      and source_message.sender_id = job.user_id::text
      and source_message.recalled_at is null
  ) into source_is_current;
  select exists (
    select 1 from atum.conversation_participants participant
    where participant.conversation_id = job.conversation_id
      and participant.participant_type = 'user' and participant.user_id = job.user_id
  ) into user_is_member;
  select exists (
    select 1 from atum.conversation_participants participant
    where participant.conversation_id = job.conversation_id
      and participant.participant_type = 'specialist' and participant.specialist = job.specialist
  ) into specialist_is_member;
  if not source_is_current or not user_is_member or not specialist_is_member then
    cancellation_code := 'turn_cancelled';
  end if;

  if cancellation_code is null then
    for memory_item in
      select value
      from jsonb_array_elements(coalesce(job.context_snapshot -> 'memory', '[]'::jsonb))
    loop
      if not exists (
        select 1 from atum.memory_entries memory
        join atum.app_memory_grants grant_entry
          on grant_entry.user_id = memory.user_id
          and grant_entry.app_id = job.app_id
          and grant_entry.category = memory.category
        where memory.id = (memory_item ->> 'entry_id')::uuid
          and memory.user_id = job.user_id
          and grant_entry.revoked_at is null
          and grant_entry.grant_version = (memory_item ->> 'grant_version')::integer
          and (memory.sensitivity = 'normal' or grant_entry.sensitivity_ceiling = 'sensitive')
      ) then
        cancellation_code := 'memory_context_revoked';
        exit;
      end if;
    end loop;
  end if;

  packet_id := nullif(job.context_snapshot ->> 'handoff_packet_id', '')::uuid;
  if cancellation_code is null and packet_id is not null and not exists (
    select 1 from atum.specialist_handoff_packets packet
    where packet.id = packet_id and packet.status = 'pending'
      and packet.claimed_turn_id = job.source_message_id
      and (packet.expires_at is null or packet.expires_at > now())
  ) then
    cancellation_code := 'handoff_revoked';
  end if;

  if cancellation_code is not null then
    update atum.specialist_turn_jobs current_job
    set status = 'failed', lease_token = null, lease_expires_at = null,
        updated_at = now(), last_error_code = cancellation_code
    where current_job.id = job.id;
    update atum.specialist_handoff_packets set claimed_turn_id = null
    where claimed_turn_id = job.source_message_id and status = 'pending';
    update atum.messages source_message set metadata = jsonb_set(
      source_message.metadata,
      '{specialist_dispatch}',
      (source_message.metadata -> 'specialist_dispatch') || jsonb_build_object(
        'state', 'failed', 'attempt', job.attempts, 'error_code', cancellation_code
      ), true
    ) where source_message.id = job.source_message_id;
    return jsonb_build_object('state', 'cancelled', 'reason', cancellation_code);
  end if;

  if introduction_offer is not null then
    if jsonb_typeof(introduction_offer) <> 'object'
      or char_length(trim(coalesce(introduction_offer ->> 'target', ''))) not between 1 and 63
      or char_length(trim(coalesce(introduction_offer ->> 'reason', ''))) not between 1 and 500
      or char_length(trim(coalesce(introduction_offer ->> 'context_summary', ''))) not between 1 and 2000
    then raise exception 'invalid_introduction_offer' using errcode = '22023'; end if;
    select * into target_app from atum.apps app
    where app.slug = lower(introduction_offer ->> 'target')
      and app.status = 'active' and app.id <> job.app_id;
    if target_app.id is null then raise exception 'invalid_introduction_target' using errcode = '22023'; end if;
    insert into atum.introductions (
      user_id, from_specialist, to_specialist, from_app_id, to_app_id,
      source_turn_id, reason, context_summary, requested_categories
    ) values (
      job.user_id, job.specialist, target_app.slug, job.app_id, target_app.id,
      job.source_message_id, trim(introduction_offer ->> 'reason'),
      trim(introduction_offer ->> 'context_summary'),
      coalesce(array(
        select distinct value::atum.memory_category
        from jsonb_array_elements_text(
          coalesce(introduction_offer -> 'requested_categories', '[]'::jsonb)
        ) value
      ), '{}'::atum.memory_category[])
    ) on conflict (source_turn_id, to_app_id) where source_turn_id is not null do nothing
    returning id into introduction_id;
    if introduction_id is null then
      select id into introduction_id from atum.introductions
      where source_turn_id = job.source_message_id and to_app_id = target_app.id;
    end if;
  end if;

  reply_metadata := jsonb_build_object(
    'turn_id', job.source_message_id,
    'dispatch_job_id', job.id
  );
  if job.invocation_app_version_id is not null then
    select * into strict invocation_version
    from atum.app_versions version_entry
    where version_entry.id = job.invocation_app_version_id
      and version_entry.app_id = job.app_id;
    reply_metadata := reply_metadata || jsonb_build_object(
      'invocation', jsonb_build_object(
        'app_version_id', invocation_version.id,
        'version', invocation_version.version,
        'protocol_version', invocation_version.protocol_version,
        'config_digest', invocation_version.config_digest
      )
    );
  end if;
  if introduction_id is not null then
    reply_metadata := reply_metadata || jsonb_build_object('introduction', jsonb_build_object(
      'introduction_id', introduction_id,
      'target', target_app.slug,
      'reason', trim(introduction_offer ->> 'reason'),
      'status', 'offered',
      'requested_categories', coalesce(introduction_offer -> 'requested_categories', '[]'::jsonb)
    ));
  end if;

  insert into atum.messages (
    id, conversation_id, sender_type, sender_id, content, kind, payload,
    metadata, reply_to_message_id
  ) values (
    target_reply_id, job.conversation_id, 'specialist', job.specialist,
    reply_text, 'text', null, reply_metadata, job.source_message_id
  ) on conflict do nothing
  returning id into canonical_reply_id;
  if canonical_reply_id is null then
    select message.id into canonical_reply_id from atum.messages message
    where message.conversation_id = job.conversation_id
      and message.sender_type = 'specialist'
      and message.sender_id = job.specialist
      and message.metadata ->> 'turn_id' = job.source_message_id::text
    limit 1;
  end if;
  if canonical_reply_id is null then raise exception 'specialist_reply_conflict'; end if;

  if introduction_id is not null then
    update atum.introductions
    set offer_message_id = canonical_reply_id
    where id = introduction_id;
  end if;
  if packet_id is not null then
    update atum.specialist_handoff_packets
    set status = 'consumed', consumed_at = now(), consumed_turn_id = job.source_message_id
    where id = packet_id and status = 'pending' and claimed_turn_id = job.source_message_id;
    update atum.introductions introduction
    set first_turn_at = coalesce(introduction.first_turn_at, now())
    where introduction.id = (
      select packet.introduction_id
      from atum.specialist_handoff_packets packet
      where packet.id = packet_id
    );
  end if;
  update atum.specialist_turn_jobs current_job
  set status = 'completed', lease_token = null, lease_expires_at = null,
      completed_at = now(), updated_at = now(), last_error_code = null,
      terminal_reply_id = canonical_reply_id
  where current_job.id = job.id;
  update atum.messages source_message set metadata = jsonb_set(
    source_message.metadata,
    '{specialist_dispatch}',
    (source_message.metadata -> 'specialist_dispatch')
      || jsonb_build_object('state', 'completed'),
    true
  ) where source_message.id = job.source_message_id;
  return jsonb_build_object(
    'state', 'completed',
    'reply_id', canonical_reply_id,
    'introduction_id', introduction_id
  );
end;
$$;
