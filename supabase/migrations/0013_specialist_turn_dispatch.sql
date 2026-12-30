-- Durable direct-specialist invocation. Browser writes create only the human
-- message; these server-owned jobs, leases, and dispatch metadata are derived
-- in the same transaction and remain service-role-only.

-- Migration 0008 used `current_time` as a PL/pgSQL variable name. PostgreSQL
-- resolves that identifier to the SQL time-of-day keyword inside statements,
-- producing a timestamptz/time comparison error on a clean database. Replace
-- the function in place with an unambiguous timestamp variable before the new
-- dispatch path begins inserting messages.
create or replace function atum.check_rate_limit(
  bucket_key text,
  limit_count integer,
  window_seconds integer
)
returns table (allowed boolean, remaining integer, retry_after_seconds integer)
language plpgsql
security definer
set search_path = ''
as $$
declare
  current_instant timestamptz := clock_timestamp();
  current_window timestamptz;
  next_count integer;
begin
  if bucket_key is null or bucket_key = '' or char_length(bucket_key) > 256 then
    raise exception 'invalid rate-limit bucket' using errcode = '22023';
  end if;
  if limit_count < 1 or window_seconds < 1 or window_seconds > 86400 then
    raise exception 'invalid rate-limit configuration' using errcode = '22023';
  end if;

  current_window := to_timestamp(
    floor(extract(epoch from current_instant) / window_seconds) * window_seconds
  );

  insert into atum.rate_limits as rate_limit (bucket, window_start, count)
  values (bucket_key, current_window, 1)
  on conflict (bucket, window_start)
  do update set count = rate_limit.count + 1
  returning count into next_count;

  delete from atum.rate_limits
  where window_start < current_instant - interval '1 day';

  allowed := next_count <= limit_count;
  remaining := greatest(limit_count - next_count, 0);
  retry_after_seconds := greatest(
    1,
    ceil(extract(epoch from current_window + make_interval(secs => window_seconds) - current_instant))::integer
  );
  return next;
end;
$$;

create table atum.specialist_turn_jobs (
  id uuid primary key,
  source_message_id uuid not null unique references atum.messages (id) on delete cascade,
  conversation_id uuid not null references atum.conversations (id) on delete cascade,
  user_id uuid not null,
  app_id uuid not null references atum.apps (id),
  specialist text not null check (specialist = lower(specialist) and char_length(specialist) between 2 and 63),
  status text not null default 'pending' check (status in ('pending', 'processing', 'completed', 'failed')),
  attempts integer not null default 0 check (attempts between 0 and 3),
  max_attempts integer not null default 3 check (max_attempts between 1 and 3),
  next_attempt_at timestamptz not null default now(),
  lease_token uuid,
  lease_expires_at timestamptz,
  last_error_code text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  completed_at timestamptz,
  check ((status = 'processing') = (lease_token is not null and lease_expires_at is not null))
);

create index specialist_turn_jobs_claim_idx
  on atum.specialist_turn_jobs (next_attempt_at, created_at)
  where status in ('pending', 'processing');

alter table atum.specialist_turn_jobs enable row level security;
revoke all on atum.specialist_turn_jobs from public, anon, authenticated;
grant all on atum.specialist_turn_jobs to service_role;

create function atum.prepare_specialist_turn_dispatch()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_specialist text;
  target_app_id uuid;
  job_id uuid;
begin
  if new.sender_type <> 'user' or new.kind <> 'text' then return new; end if;

  select lower(c.specialist), a.id
    into target_specialist, target_app_id
  from atum.conversations c
  join atum.apps a on a.slug = lower(c.specialist) and a.status = 'active'
  where c.id = new.conversation_id and c.specialist is not null;

  if target_specialist is null then return new; end if;
  job_id := gen_random_uuid();
  new.metadata := jsonb_set(
    coalesce(new.metadata, '{}'::jsonb),
    '{specialist_dispatch}',
    jsonb_build_object(
      'job_id', job_id,
      'specialist', target_specialist,
      'state', 'pending',
      'attempt', 0
    ),
    true
  );
  return new;
end;
$$;

create function atum.enqueue_specialist_turn_dispatch()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  dispatch jsonb := new.metadata -> 'specialist_dispatch';
  target_app_id uuid;
begin
  if dispatch is null then return new; end if;
  select id into target_app_id from atum.apps
    where slug = dispatch ->> 'specialist' and status = 'active';
  if target_app_id is null then raise exception 'specialist app is not active'; end if;

  insert into atum.specialist_turn_jobs (
    id, source_message_id, conversation_id, user_id, app_id, specialist
  ) values (
    (dispatch ->> 'job_id')::uuid,
    new.id,
    new.conversation_id,
    new.sender_id::uuid,
    target_app_id,
    dispatch ->> 'specialist'
  ) on conflict (source_message_id) do nothing;
  return new;
end;
$$;

revoke all on function atum.prepare_specialist_turn_dispatch() from public, anon, authenticated;
revoke all on function atum.enqueue_specialist_turn_dispatch() from public, anon, authenticated;

create trigger messages_prepare_specialist_turn_dispatch
  before insert on atum.messages
  for each row execute function atum.prepare_specialist_turn_dispatch();

create trigger messages_enqueue_specialist_turn_dispatch
  after insert on atum.messages
  for each row execute function atum.enqueue_specialist_turn_dispatch();

create function atum.claim_specialist_turn_jobs(batch_size integer default 3, lease_seconds integer default 150)
returns setof atum.specialist_turn_jobs
language sql
security definer
set search_path = ''
as $$
  with exhausted as materialized (
    update atum.specialist_turn_jobs job
    set status = 'failed', lease_token = null, lease_expires_at = null,
        updated_at = now(), last_error_code = 'lease_expired'
    where job.status = 'processing'
      and job.lease_expires_at < now()
      and job.attempts >= job.max_attempts
    returning job.source_message_id, job.attempts
  ), exhausted_marked as (
    update atum.messages message
    set metadata = jsonb_set(
      message.metadata,
      '{specialist_dispatch}',
      (message.metadata -> 'specialist_dispatch') || jsonb_build_object(
        'state', 'failed',
        'attempt', exhausted.attempts,
        'error_code', 'lease_expired'
      ),
      true
    )
    from exhausted
    where message.id = exhausted.source_message_id
    returning message.id
  ), candidates as materialized (
    select job.id
    from atum.specialist_turn_jobs job
    where (
      (job.status = 'pending' and job.next_attempt_at <= now())
      or (job.status = 'processing' and job.lease_expires_at < now() and job.attempts < job.max_attempts)
    )
    order by job.next_attempt_at, job.created_at
    for update skip locked
    limit greatest(1, least(batch_size, 10))
  ), claimed as materialized (
    update atum.specialist_turn_jobs job
    set status = 'processing',
        attempts = job.attempts + 1,
        lease_token = gen_random_uuid(),
        lease_expires_at = now() + make_interval(secs => greatest(30, least(lease_seconds, 300))),
        updated_at = now(),
        last_error_code = null
    from candidates
    where job.id = candidates.id
    returning job.*
  ), marked as (
    update atum.messages message
    set metadata = jsonb_set(
      message.metadata,
      '{specialist_dispatch}',
      (message.metadata -> 'specialist_dispatch') || jsonb_build_object('state', 'processing', 'attempt', claimed.attempts),
      true
    )
    from claimed
    where message.id = claimed.source_message_id
    returning message.id
  )
  select claimed.* from claimed;
$$;

create function atum.claim_specialist_turn_job(target_message_id uuid, target_specialist text, lease_seconds integer default 150)
returns setof atum.specialist_turn_jobs
language sql
security definer
set search_path = ''
as $$
  with candidate as materialized (
    select job.id
    from atum.specialist_turn_jobs job
    where job.source_message_id = target_message_id
      and job.specialist = lower(target_specialist)
      and job.status = 'pending'
      and job.next_attempt_at <= now()
    for update skip locked
  ), claimed as materialized (
    update atum.specialist_turn_jobs job
    set status = 'processing',
        attempts = job.attempts + 1,
        lease_token = gen_random_uuid(),
        lease_expires_at = now() + make_interval(secs => greatest(30, least(lease_seconds, 300))),
        updated_at = now(),
        last_error_code = null
    from candidate
    where job.id = candidate.id
    returning job.*
  ), marked as (
    update atum.messages message
    set metadata = jsonb_set(
      message.metadata,
      '{specialist_dispatch}',
      (message.metadata -> 'specialist_dispatch') || jsonb_build_object('state', 'processing', 'attempt', claimed.attempts),
      true
    )
    from claimed
    where message.id = claimed.source_message_id
    returning message.id
  )
  select claimed.* from claimed;
$$;

create function atum.specialist_turn_job_is_current(target_job_id uuid, target_lease_token uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from atum.specialist_turn_jobs job
    where job.id = target_job_id
      and job.status = 'processing'
      and job.lease_token = target_lease_token
      and job.lease_expires_at > now()
  );
$$;

create function atum.complete_specialist_turn_job(target_job_id uuid, target_lease_token uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  source_id uuid;
begin
  update atum.specialist_turn_jobs job
  set status = 'completed', lease_token = null, lease_expires_at = null,
      completed_at = now(), updated_at = now(), last_error_code = null
  where job.id = target_job_id and job.status = 'processing'
    and job.lease_token = target_lease_token and job.lease_expires_at > now()
  returning job.source_message_id into source_id;
  if source_id is null then return false; end if;

  update atum.messages message
  set metadata = jsonb_set(
    message.metadata,
    '{specialist_dispatch}',
    (message.metadata -> 'specialist_dispatch') || jsonb_build_object('state', 'completed'),
    true
  ) where message.id = source_id;
  return true;
end;
$$;

-- Fence the only user-visible side effect and job completion in one database
-- transaction. Locking the job row prevents an expired-lease reclaimer from
-- overtaking a worker between validation and reply persistence.
create function atum.persist_specialist_turn_reply(
  target_job_id uuid,
  target_lease_token uuid,
  target_reply_id uuid,
  reply_text text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  job atum.specialist_turn_jobs%rowtype;
  canonical_reply_id uuid;
  source_is_current boolean;
  user_is_member boolean;
  specialist_is_member boolean;
begin
  select * into job
  from atum.specialist_turn_jobs candidate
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
      and participant.participant_type = 'user'
      and participant.user_id = job.user_id
  ) into user_is_member;
  select exists (
    select 1 from atum.conversation_participants participant
    where participant.conversation_id = job.conversation_id
      and participant.participant_type = 'specialist'
      and participant.specialist = job.specialist
  ) into specialist_is_member;

  if not source_is_current or not user_is_member or not specialist_is_member then
    update atum.specialist_turn_jobs current_job
    set status = 'failed', lease_token = null, lease_expires_at = null,
        updated_at = now(), last_error_code = 'turn_cancelled'
    where current_job.id = job.id;
    update atum.messages source_message
    set metadata = jsonb_set(
      source_message.metadata,
      '{specialist_dispatch}',
      (source_message.metadata -> 'specialist_dispatch') || jsonb_build_object(
        'state', 'failed',
        'attempt', job.attempts,
        'error_code', 'turn_cancelled'
      ),
      true
    ) where source_message.id = job.source_message_id;
    return jsonb_build_object('state', 'cancelled');
  end if;

  insert into atum.messages (
    id, conversation_id, sender_type, sender_id, content, kind, payload,
    metadata, reply_to_message_id
  ) values (
    target_reply_id, job.conversation_id, 'specialist', job.specialist,
    reply_text, 'text', null,
    jsonb_build_object('turn_id', job.source_message_id, 'dispatch_job_id', job.id),
    job.source_message_id
  ) on conflict do nothing
  returning id into canonical_reply_id;

  if canonical_reply_id is null then
    select message.id into canonical_reply_id
    from atum.messages message
    where message.conversation_id = job.conversation_id
      and message.sender_type = 'specialist'
      and message.sender_id = job.specialist
      and message.metadata ->> 'turn_id' = job.source_message_id::text
    limit 1;
  end if;
  if canonical_reply_id is null then
    raise exception 'specialist_reply_conflict';
  end if;

  update atum.specialist_turn_jobs current_job
  set status = 'completed', lease_token = null, lease_expires_at = null,
      completed_at = now(), updated_at = now(), last_error_code = null
  where current_job.id = job.id;

  update atum.messages source_message
  set metadata = jsonb_set(
    source_message.metadata,
    '{specialist_dispatch}',
    (source_message.metadata -> 'specialist_dispatch') || jsonb_build_object('state', 'completed'),
    true
  ) where source_message.id = job.source_message_id;

  return jsonb_build_object('state', 'completed', 'reply_id', canonical_reply_id);
end;
$$;

create function atum.fail_specialist_turn_job(
  target_job_id uuid,
  target_lease_token uuid,
  error_code text,
  retryable boolean default true
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  source_id uuid;
  next_state text;
  attempt_count integer;
begin
  update atum.specialist_turn_jobs job
  set status = case when retryable and job.attempts < job.max_attempts then 'pending' else 'failed' end,
      next_attempt_at = case when retryable and job.attempts < job.max_attempts
        then now() + make_interval(secs => 15 * job.attempts * job.attempts)
        else job.next_attempt_at end,
      lease_token = null, lease_expires_at = null, updated_at = now(),
      last_error_code = left(coalesce(nullif(error_code, ''), 'turn_failed'), 100)
  where job.id = target_job_id and job.status = 'processing' and job.lease_token = target_lease_token
  returning job.source_message_id, job.status, job.attempts into source_id, next_state, attempt_count;
  if source_id is null then return false; end if;

  update atum.messages message
  set metadata = jsonb_set(
    message.metadata,
    '{specialist_dispatch}',
    (message.metadata -> 'specialist_dispatch') || jsonb_build_object(
      'state', next_state,
      'attempt', attempt_count,
      'error_code', left(coalesce(nullif(error_code, ''), 'turn_failed'), 100)
    ),
    true
  ) where message.id = source_id;
  return true;
end;
$$;

create function atum.retry_specialist_turn_job(target_message_id uuid, target_specialist text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  job_id uuid;
begin
  update atum.specialist_turn_jobs job
  set status = 'pending', attempts = 0, next_attempt_at = now(),
      lease_token = null, lease_expires_at = null, last_error_code = null, updated_at = now()
  where job.source_message_id = target_message_id
    and job.specialist = lower(target_specialist) and job.status = 'failed'
  returning job.id into job_id;
  if job_id is null then return false; end if;

  update atum.messages message
  set metadata = jsonb_set(
    message.metadata,
    '{specialist_dispatch}',
    (message.metadata -> 'specialist_dispatch') - 'error_code' || jsonb_build_object('state', 'pending', 'attempt', 0),
    true
  ) where message.id = target_message_id;
  return true;
end;
$$;

revoke all on function atum.claim_specialist_turn_jobs(integer, integer) from public, anon, authenticated;
revoke all on function atum.claim_specialist_turn_job(uuid, text, integer) from public, anon, authenticated;
revoke all on function atum.specialist_turn_job_is_current(uuid, uuid) from public, anon, authenticated;
revoke all on function atum.complete_specialist_turn_job(uuid, uuid) from public, anon, authenticated;
revoke all on function atum.persist_specialist_turn_reply(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function atum.fail_specialist_turn_job(uuid, uuid, text, boolean) from public, anon, authenticated;
revoke all on function atum.retry_specialist_turn_job(uuid, text) from public, anon, authenticated;
grant execute on function atum.claim_specialist_turn_jobs(integer, integer) to service_role;
grant execute on function atum.claim_specialist_turn_job(uuid, text, integer) to service_role;
grant execute on function atum.specialist_turn_job_is_current(uuid, uuid) to service_role;
grant execute on function atum.complete_specialist_turn_job(uuid, uuid) to service_role;
grant execute on function atum.persist_specialist_turn_reply(uuid, uuid, uuid, text) to service_role;
grant execute on function atum.fail_specialist_turn_job(uuid, uuid, text, boolean) to service_role;
grant execute on function atum.retry_specialist_turn_job(uuid, text) to service_role;

-- The queue is durable even when the request that created it disappears. The
-- scheduler lives beside the queue: pg_cron asks the authenticated shell route
-- to reclaim due and expired leases once per minute. Operators provision the
-- two values in Supabase Vault; missing values make the invocation a safe no-op.
create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron;

create function atum.invoke_specialist_turn_reconciler()
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  shell_url text;
  cron_secret text;
  request_id bigint;
begin
  select decrypted_secret into shell_url from vault.decrypted_secrets where name = 'atum_shell_url' limit 1;
  select decrypted_secret into cron_secret from vault.decrypted_secrets where name = 'atum_cron_secret' limit 1;
  if nullif(shell_url, '') is null or nullif(cron_secret, '') is null then return null; end if;

  select net.http_post(
    url := rtrim(shell_url, '/') || '/api/cron/specialist-turns',
    headers := jsonb_build_object('authorization', 'Bearer ' || cron_secret, 'content-type', 'application/json'),
    body := '{}'::jsonb,
    timeout_milliseconds := 180000
  ) into request_id;
  return request_id;
end;
$$;

revoke all on function atum.invoke_specialist_turn_reconciler() from public, anon, authenticated;
grant execute on function atum.invoke_specialist_turn_reconciler() to service_role;

do $$
declare existing_job bigint;
begin
  select jobid into existing_job from cron.job where jobname = 'atum-specialist-turns' limit 1;
  if existing_job is not null then perform cron.unschedule(existing_job); end if;
  perform cron.schedule(
    'atum-specialist-turns',
    '* * * * *',
    'select atum.invoke_specialist_turn_reconciler()'
  );
end;
$$;
