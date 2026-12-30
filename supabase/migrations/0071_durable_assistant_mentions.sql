-- Durable assistant mentions. Mention work is a specialization of the canonical
-- specialist_turn_jobs lease, never a second turn-job ledger.

create table atum.message_mentions (
  id uuid primary key default gen_random_uuid(),
  message_id uuid not null references atum.messages(id) on delete cascade,
  conversation_id uuid not null references atum.conversations(id) on delete cascade,
  mentioned_agent text not null check (mentioned_agent = lower(mentioned_agent)),
  owner_user_id uuid not null references auth.users(id) on delete cascade,
  revision integer not null default 0 check (revision >= 0),
  start_offset integer not null check (start_offset >= 0),
  end_offset integer not null check (end_offset > start_offset),
  created_at timestamptz not null default now(),
  unique (message_id, mentioned_agent, revision)
);

alter table atum.message_mentions enable row level security;
revoke all on atum.message_mentions from public, anon, authenticated, service_role;
grant all on atum.message_mentions to service_role;

alter table atum.specialist_turn_jobs
  add column mention_agent text,
  add column mention_owner_user_id uuid references auth.users(id) on delete restrict,
  add column mention_revision integer,
  add column owner_managed_reservation_id uuid references atum.owner_managed_reservations(id) on delete restrict,
  add column provider_completion_key text,
  add column dead_lettered_at timestamptz,
  add column operator_replay_count integer not null default 0 check (operator_replay_count between 0 and 100),
  add constraint specialist_turn_jobs_mention_shape check (
    (mention_agent is null and mention_owner_user_id is null and mention_revision is null)
    or (mention_agent is not null and mention_owner_user_id is not null and mention_revision is not null
      and specialist = 'troly' and mention_agent = 'binh-minh' and mention_revision >= 0)
  );

create unique index specialist_turn_jobs_mention_idempotency_key
  on atum.specialist_turn_jobs(source_message_id, mention_agent, mention_revision)
  where mention_agent is not null;
create unique index messages_mention_reply_provenance_key
  on atum.messages ((metadata->>'mention_job_id'))
  where metadata ? 'mention_job_id';

-- The legacy reconciler drains only direct-specialist jobs. Without this
-- partition fence it could claim a mention row and run it through the
-- unmetered specialist adapter before the mention worker sees it.
create or replace function atum.claim_specialist_turn_jobs(batch_size integer default 3, lease_seconds integer default 150)
returns setof atum.specialist_turn_jobs language sql security definer set search_path='' as $$
  with exhausted as materialized (
    update atum.specialist_turn_jobs job set status='failed',lease_token=null,lease_expires_at=null,
      updated_at=now(),last_error_code='lease_expired'
    where job.mention_agent is null and job.status='processing' and job.lease_expires_at<now()
      and job.attempts>=job.max_attempts returning job.source_message_id,job.attempts
  ), exhausted_marked as (
    update atum.messages message set metadata=jsonb_set(message.metadata,'{specialist_dispatch}',
      (message.metadata->'specialist_dispatch')||jsonb_build_object('state','failed','attempt',exhausted.attempts,'error_code','lease_expired'),true)
    from exhausted where message.id=exhausted.source_message_id returning message.id
  ), candidates as materialized (
    select job.id from atum.specialist_turn_jobs job where job.mention_agent is null and (
      (job.status='pending' and job.next_attempt_at<=now()) or
      (job.status='processing' and job.lease_expires_at<now() and job.attempts<job.max_attempts))
    order by job.next_attempt_at,job.created_at for update skip locked limit greatest(1,least(batch_size,10))
  ), claimed as materialized (
    update atum.specialist_turn_jobs job set status='processing',attempts=job.attempts+1,
      lease_token=gen_random_uuid(),lease_expires_at=now()+make_interval(secs=>greatest(30,least(lease_seconds,300))),
      updated_at=now(),last_error_code=null from candidates where job.id=candidates.id returning job.*
  ), marked as (
    update atum.messages message set metadata=jsonb_set(message.metadata,'{specialist_dispatch}',
      (message.metadata->'specialist_dispatch')||jsonb_build_object('state','processing','attempt',claimed.attempts),true)
    from claimed where message.id=claimed.source_message_id returning message.id
  ) select claimed.* from claimed;
$$;

-- Message, structured entity, and durable job commit or roll back together.
create function atum.enqueue_mention_message(
  target_message_id uuid,
  target_conversation_id uuid,
  target_content text,
  target_locale text,
  target_mentioned_agent text,
  target_owner_user_id uuid,
  target_revision integer,
  target_start_offset integer,
  target_end_offset integer,
  target_reply_to_message_id uuid default null
) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  caller uuid := (select auth.uid());
  app_row atum.apps%rowtype;
  existing atum.messages%rowtype;
  job_id uuid := gen_random_uuid();
begin
  if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
  if target_mentioned_agent <> 'binh-minh' or target_revision < 0
    or target_locale not in ('vi','en') or length(btrim(target_content)) not between 1 and 50000
    or target_start_offset < 0 or target_end_offset <= target_start_offset then
    raise exception 'invalid_mention' using errcode='22023';
  end if;
  if not exists(select 1 from atum.conversation_participants p where p.conversation_id=target_conversation_id
    and p.participant_type='user' and p.user_id=caller) then
    raise exception 'not_conversation_participant' using errcode='42501';
  end if;
  if not exists(select 1 from atum.conversation_participants p where p.conversation_id=target_conversation_id
    and p.participant_type='user' and p.user_id=target_owner_user_id) then
    raise exception 'mention_owner_not_participant' using errcode='42501';
  end if;
  select * into existing from atum.messages m where m.id=target_message_id;
  if existing.id is not null then
    if existing.sender_type <> 'user' or existing.sender_id <> caller::text
      or existing.conversation_id <> target_conversation_id or existing.content <> btrim(target_content) then
      raise exception 'message_idempotency_conflict' using errcode='23505';
    end if;
    return jsonb_build_object('message_id',existing.id,'job_id',(select j.id from atum.specialist_turn_jobs j
      where j.source_message_id=existing.id and j.mention_agent=target_mentioned_agent and j.mention_revision=target_revision),'created',false);
  end if;
  select * into app_row from atum.apps a where a.slug='troly' and a.status='active' for share;
  if app_row.id is null then raise exception 'assistant_unavailable' using errcode='55000'; end if;
  -- Explicit sender_type is the loop fence: assistant/specialist output cannot enter this RPC.
  insert into atum.messages(id,conversation_id,sender_type,sender_id,content,metadata,reply_to_message_id)
    values(target_message_id,target_conversation_id,'user',caller::text,btrim(target_content),
      jsonb_build_object('client_message_id',target_message_id,'locale',target_locale,'mention_dispatch',
        jsonb_build_object('job_id',job_id,'agent',target_mentioned_agent,'revision',target_revision,'state','pending')),
      target_reply_to_message_id);
  insert into atum.message_mentions(message_id,conversation_id,mentioned_agent,owner_user_id,revision,start_offset,end_offset)
    values(target_message_id,target_conversation_id,target_mentioned_agent,target_owner_user_id,target_revision,target_start_offset,target_end_offset)
    on conflict(message_id,mentioned_agent,revision) do nothing;
  insert into atum.specialist_turn_jobs(id,source_message_id,conversation_id,user_id,app_id,specialist,
    invocation_app_version_id,mention_agent,mention_owner_user_id,mention_revision)
    values(job_id,target_message_id,target_conversation_id,caller,app_row.id,'troly',case when exists(
      select 1 from atum.app_versions v where v.id=app_row.active_version_id and v.app_id=app_row.id
        and v.status='approved' and v.conformance_status='passed') then app_row.active_version_id else null end,
      target_mentioned_agent,target_owner_user_id,target_revision)
    on conflict(source_message_id,mention_agent,mention_revision) where mention_agent is not null do nothing;
  return jsonb_build_object('message_id',target_message_id,'job_id',job_id,'created',true);
end; $$;

create function atum.claim_mention_turn_jobs(target_user_id uuid, batch_size integer default 3, lease_seconds integer default 150)
returns setof atum.specialist_turn_jobs language plpgsql security definer set search_path = '' as $$
begin
  -- Authorization is deliberately re-evaluated while rows are locked for claim.
  update atum.specialist_turn_jobs j set status='failed',last_error_code='lease_expired',dead_lettered_at=now(),
    lease_token=null,lease_expires_at=null,updated_at=now()
  where j.mention_agent is not null and j.user_id=target_user_id and j.status='processing'
    and j.lease_expires_at<now() and j.attempts>=j.max_attempts;
  update atum.specialist_turn_jobs j set status='failed',last_error_code='membership_revoked',dead_lettered_at=now(),
    lease_token=null,lease_expires_at=null,updated_at=now()
  where j.mention_agent is not null and j.user_id=target_user_id and j.status in ('pending','processing') and (not exists(
    select 1 from atum.conversation_participants p where p.conversation_id=j.conversation_id
      and p.participant_type='user' and p.user_id=j.user_id) or not exists(
    select 1 from atum.conversation_participants p where p.conversation_id=j.conversation_id
      and p.participant_type='user' and p.user_id=j.mention_owner_user_id));
  return query
  with candidates as materialized (
    select j.id from atum.specialist_turn_jobs j
    where j.mention_agent is not null and j.user_id=target_user_id and ((j.status='pending' and j.next_attempt_at<=now())
      or (j.status='processing' and j.lease_expires_at<now() and j.attempts<j.max_attempts))
      and exists(select 1 from atum.conversation_participants p where p.conversation_id=j.conversation_id
        and p.participant_type='user' and p.user_id=j.user_id)
      and exists(select 1 from atum.conversation_participants p where p.conversation_id=j.conversation_id
        and p.participant_type='user' and p.user_id=j.mention_owner_user_id)
    order by j.next_attempt_at,j.created_at for update skip locked limit greatest(1,least(batch_size,10))
  ) update atum.specialist_turn_jobs j set status='processing',attempts=j.attempts+1,
    lease_token=gen_random_uuid(),lease_expires_at=now()+make_interval(secs=>greatest(30,least(lease_seconds,300))),
    updated_at=now(),last_error_code=null from candidates where j.id=candidates.id returning j.*;
end; $$;

create function atum.heartbeat_mention_turn_job(target_job_id uuid,target_lease_token uuid,lease_seconds integer default 150)
returns boolean language sql security definer set search_path='' as $$
  update atum.specialist_turn_jobs j set lease_expires_at=now()+make_interval(secs=>greatest(30,least(lease_seconds,300))),updated_at=now()
  where j.id=target_job_id and j.mention_agent is not null and j.status='processing'
    and j.lease_token=target_lease_token and j.lease_expires_at>now() returning true;
$$;

create function atum.dead_letter_mention_turn_job(target_job_id uuid,target_lease_token uuid,error_code text)
returns boolean language plpgsql security definer set search_path='' as $$
declare source_id uuid;
begin
  update atum.specialist_turn_jobs j set status='failed',lease_token=null,lease_expires_at=null,
    last_error_code=left(error_code,100),dead_lettered_at=now(),updated_at=now()
  where j.id=target_job_id and j.mention_agent is not null and j.status='processing' and j.lease_token=target_lease_token
  returning j.source_message_id into source_id;
  if source_id is null then return false; end if;
  update atum.messages set metadata=jsonb_set(metadata,'{mention_dispatch}',
    (metadata->'mention_dispatch')||jsonb_build_object('state','dead_lettered','error_code',left(error_code,100)),true)
  where id=source_id;
  return true;
end;
$$;

create function atum.replay_dead_lettered_mention_job(target_job_id uuid)
returns boolean language plpgsql security definer set search_path='' as $$
declare source_id uuid;
begin
  update atum.specialist_turn_jobs j set status='pending',attempts=0,next_attempt_at=now(),lease_token=null,
    lease_expires_at=null,last_error_code=null,dead_lettered_at=null,retry_generation=j.retry_generation+1,
    operator_replay_count=j.operator_replay_count+1,updated_at=now()
  where j.id=target_job_id and j.mention_agent is not null and j.status='failed'
    and j.operator_replay_count<100 and j.terminal_reply_id is null returning j.source_message_id into source_id;
  if source_id is null then return false; end if;
  update atum.messages set metadata=jsonb_set(metadata,'{mention_dispatch}',
    ((metadata->'mention_dispatch')-'error_code')||jsonb_build_object('state','pending'),true) where id=source_id;
  return true;
end;
$$;

create function atum.persist_mention_turn_reply(target_job_id uuid,target_lease_token uuid,target_reply_id uuid,reply_text text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare j atum.specialist_turn_jobs%rowtype; reply_id uuid;
begin
  select * into j from atum.specialist_turn_jobs where id=target_job_id for update;
  if j.id is null or j.mention_agent is null then return null; end if;
  select id into reply_id from atum.messages where metadata->>'mention_job_id'=j.id::text;
  if reply_id is not null then
    if j.status <> 'completed' then update atum.specialist_turn_jobs set status='completed',terminal_reply_id=reply_id,
      lease_token=null,lease_expires_at=null,completed_at=now(),updated_at=now() where id=j.id; end if;
    return jsonb_build_object('state','completed','reply_id',reply_id,'deduplicated',true);
  end if;
  if j.status<>'processing' or j.lease_token<>target_lease_token or j.lease_expires_at<=now() then return null; end if;
  if not exists(select 1 from atum.conversation_participants p where p.conversation_id=j.conversation_id
    and p.participant_type='user' and p.user_id=j.user_id) or not exists(
    select 1 from atum.conversation_participants p where p.conversation_id=j.conversation_id
    and p.participant_type='user' and p.user_id=j.mention_owner_user_id) then
    perform atum.dead_letter_mention_turn_job(j.id,j.lease_token,'membership_revoked');
    return jsonb_build_object('state','dead_lettered','error_code','membership_revoked');
  end if;
  insert into atum.messages(id,conversation_id,sender_type,sender_id,content,metadata,reply_to_message_id)
    values(target_reply_id,j.conversation_id,'specialist','troly',reply_text,
      jsonb_build_object('mention_job_id',j.id,'mention_message_id',j.source_message_id,'assistant_of',j.mention_owner_user_id,
        'turn_id',j.source_message_id,'dispatch_job_id',j.id),j.source_message_id)
    on conflict do nothing returning id into reply_id;
  if reply_id is null then select id into reply_id from atum.messages where metadata->>'mention_job_id'=j.id::text; end if;
  update atum.specialist_turn_jobs set status='completed',terminal_reply_id=reply_id,lease_token=null,lease_expires_at=null,
    completed_at=now(),updated_at=now(),last_error_code=null where id=j.id;
  update atum.messages set metadata=jsonb_set(metadata,'{mention_dispatch}',
    (metadata->'mention_dispatch')||jsonb_build_object('state','completed','reply_id',reply_id),true) where id=j.source_message_id;
  return jsonb_build_object('state','completed','reply_id',reply_id,'deduplicated',false);
end; $$;

revoke all on function atum.enqueue_mention_message(uuid,uuid,text,text,text,uuid,integer,integer,integer,uuid),
  atum.claim_mention_turn_jobs(uuid,integer,integer),atum.heartbeat_mention_turn_job(uuid,uuid,integer),
  atum.dead_letter_mention_turn_job(uuid,uuid,text),atum.replay_dead_lettered_mention_job(uuid),
  atum.persist_mention_turn_reply(uuid,uuid,uuid,text) from public,anon,authenticated,service_role;
grant execute on function atum.enqueue_mention_message(uuid,uuid,text,text,text,uuid,integer,integer,integer,uuid) to authenticated;
grant execute on function atum.claim_mention_turn_jobs(uuid,integer,integer),atum.heartbeat_mention_turn_job(uuid,uuid,integer),
  atum.dead_letter_mention_turn_job(uuid,uuid,text),atum.replay_dead_lettered_mention_job(uuid),
  atum.persist_mention_turn_reply(uuid,uuid,uuid,text) to service_role;
