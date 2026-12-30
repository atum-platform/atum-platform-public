-- S2: owner-invoked assistant attribution; legacy 0083 requests keep their ledger.
-- 0086/0087 are left for the concurrent human-room foundation/access. This migration depends
-- only on 0085. All new writes are caller-explicit, service-role-only RPCs.

alter table atum.message_mentions
  alter column mentioned_agent drop not null,
  add column target_type text,
  add column assistant_id uuid references atum.assistants(id) on delete cascade,
  add column specialist_id text,
  add constraint message_mentions_target_shape check (
    (target_type is null and mentioned_agent is not null and assistant_id is null and specialist_id is null)
    or (target_type is not null and target_type='assistant' and mentioned_agent is null and assistant_id is not null and specialist_id is null)
    or (target_type is not null and target_type='specialist' and mentioned_agent is null and assistant_id is null and specialist_id is not null)
  );
create unique index message_mentions_assistant_span_key
  on atum.message_mentions(message_id,source_version,assistant_id,start_offset)
  where target_type='assistant';

create table atum.addressed_turn_jobs (
  id uuid primary key default gen_random_uuid(),
  source_message_id uuid not null references atum.messages(id) on delete cascade,
  conversation_id uuid not null references atum.conversations(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  target_type text not null,
  assistant_id uuid references atum.assistants(id) on delete cascade,
  specialist_id text,
  target_revision integer not null check (target_revision >= 1),
  source_version integer not null check (source_version >= 1),
  display_name text not null,
  avatar text not null default '',
  status text not null default 'pending' check (status in ('pending','processing','completed','dead_lettered')),
  attempts integer not null default 0 check (attempts >= 0),
  max_attempts integer not null default 3 check (max_attempts between 1 and 5),
  next_attempt_at timestamptz not null default now(),
  lease_token uuid,
  lease_expires_at timestamptz,
  last_error_code text,
  terminal_reply_id uuid references atum.messages(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  completed_at timestamptz,
  constraint addressed_turn_target_shape check (
    (target_type='assistant' and assistant_id is not null and specialist_id is null)
    or (target_type='specialist' and assistant_id is null and specialist_id is not null)
  ),
  constraint addressed_turn_lease_shape check (
    (status='processing' and lease_token is not null and lease_expires_at is not null)
    or (status<>'processing' and lease_token is null and lease_expires_at is null)
  )
);
create unique index addressed_turn_assistant_key
  on atum.addressed_turn_jobs(source_message_id,source_version,assistant_id) where target_type='assistant';
create unique index addressed_turn_specialist_key
  on atum.addressed_turn_jobs(source_message_id,source_version,specialist_id) where target_type='specialist';
create index addressed_turn_claim_idx on atum.addressed_turn_jobs(user_id,next_attempt_at,created_at)
  where status in ('pending','processing');
create index addressed_turn_conversation_idx on atum.addressed_turn_jobs(conversation_id,source_message_id)
  where status in ('pending','processing');
create index addressed_turn_assistant_idx on atum.addressed_turn_jobs(assistant_id,source_message_id)
  where status in ('pending','processing');
create unique index messages_addressed_reply_key on atum.messages((metadata->>'addressed_job_id'))
  where metadata ? 'addressed_job_id';
alter table atum.addressed_turn_jobs enable row level security;
revoke all on atum.addressed_turn_jobs from public,anon,authenticated,service_role;
grant all on atum.addressed_turn_jobs to service_role;

-- This is the only room-eligibility seam. Groups may extend it in their own
-- reviewed migration; S2 allows normal two-human DMs only, without app members.
create function atum_private.addressed_conversation_allowed(actor uuid, conversation uuid)
returns boolean language sql stable security definer set search_path='' as $$
  select actor is not null
    and atum.desktop_is_conversation_member(actor,conversation)
    and not atum.conversation_has_block(conversation,actor)
    and (select count(*)=2 and bool_and(p.participant_type='user')
      from atum.conversation_participants p where p.conversation_id=conversation)
    and not exists(select 1 from atum.account_memberships a where a.user_id=actor and a.status<>'active')
    and (not coalesce((select data_access_enforced from atum_private.account_membership_runtime_settings where singleton),true)
      or exists(select 1 from atum.account_memberships a where a.user_id=actor and a.status='active'));
$$;

create function atum.desktop_mention_targets(actor_user_id uuid,target_conversation_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if not atum_private.addressed_conversation_allowed(actor_user_id,target_conversation_id) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  return jsonb_build_object('contract','atum.addressed-mentions/1','mention_cardinality',8,'targets',
    coalesce((select jsonb_agg(jsonb_build_object('target',jsonb_build_object('type','assistant','id',a.id),
      'revision',a.lifecycle_revision,'display_name',a.display_name,'avatar',a.avatar)
      order by a.is_default desc,a.display_name,a.id)
      from atum.assistants a where a.owner_user_id=actor_user_id and a.status='active'),'[]'::jsonb));
end; $$;

-- All lifecycle writers lock source message BEFORE job. Status updates retain
-- source version and content, but publish a normal message sync/realtime event.
create function atum_private.addressed_refresh_source()
returns trigger language plpgsql security definer set search_path='' as $$
declare rows jsonb; aggregate_state text;
begin
  select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
    'target_type',j.target_type,'target_id',coalesce(j.assistant_id::text,j.specialist_id),
    'display_name',j.display_name,'avatar',j.avatar,'revision',j.target_revision,'job_id',j.id,
    'state',j.status,'error_code',j.last_error_code,'reply_id',j.terminal_reply_id)) order by j.created_at,j.id),
    case when bool_or(j.status='processing') then 'processing'
      when bool_or(j.status='pending') then 'pending'
      when bool_and(j.status='completed') then 'completed' else 'dead_lettered' end
    into rows,aggregate_state from atum.addressed_turn_jobs j where j.source_message_id=new.source_message_id;
  update atum.messages set metadata=metadata || jsonb_build_object('target_dispatches',rows,
    'mention_dispatch',jsonb_build_object('agent','binh-minh','revision',0,'state',aggregate_state))
    where id=new.source_message_id;
  return new;
end; $$;
create trigger addressed_turn_refresh_source after insert or update of status,last_error_code,terminal_reply_id
  on atum.addressed_turn_jobs for each row execute function atum_private.addressed_refresh_source();

create function atum.desktop_enqueue_addressed_message(
  actor_user_id uuid,target_conversation_id uuid,target_message_id uuid,target_content text,
  target_locale text,target_mentions jsonb,target_reply_to_message_id uuid
) returns jsonb language plpgsql security definer set search_path='' as $$
declare source atum.messages%rowtype; assistant atum.assistants%rowtype; item jsonb;
  request_shape jsonb; fingerprint text; start_pos integer; end_pos integer; previous_end integer:=0;
  rate_allowed boolean; wanted_revision integer; wanted_id uuid; token text; item_count integer;
begin
  if actor_user_id is null or target_message_id is null or target_conversation_id is null
    or target_content is null or char_length(btrim(target_content)) not between 1 and 20000
    or target_locale is null or target_locale not in ('vi','en')
    or jsonb_typeof(target_mentions) is distinct from 'object'
    or target_mentions->>'contract' is distinct from 'atum.addressed-mentions/1'
    or jsonb_typeof(target_mentions->'targets') is distinct from 'array'
    or (select count(*) from jsonb_object_keys(target_mentions))<>2 then
    raise exception 'invalid_mention' using errcode='22023';
  end if;
  item_count:=jsonb_array_length(target_mentions->'targets');
  if item_count not between 1 and 8 then raise exception 'invalid_mention' using errcode='22023'; end if;
  -- Serialize creation with block/leave/suspension so a revoke cannot scan
  -- past an uncommitted new job and later restore its old consent.
  perform pg_advisory_xact_lock(hashtextextended('addressed-conversation:'||target_conversation_id::text,0));
  if not atum_private.addressed_conversation_allowed(actor_user_id,target_conversation_id) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  request_shape:=jsonb_build_object('content',btrim(target_content),'locale',target_locale,
    'mentions',target_mentions,'reply_to_message_id',target_reply_to_message_id);
  -- Retain a digest, not the old plaintext: peers can read message metadata
  -- even after content has been edited or recalled.
  fingerprint:=encode(extensions.digest(request_shape::text,'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended('desktop-message:'||actor_user_id::text||':'||
    target_conversation_id::text||':'||target_message_id::text,0));
  select * into source from atum.messages m where m.id=target_message_id or
    (m.conversation_id=target_conversation_id and m.sender_type='user' and m.sender_id=actor_user_id::text
      and m.client_message_id=target_message_id) for update;
  if found then
    if source.sender_type<>'user' or source.sender_id<>actor_user_id::text
      or source.conversation_id<>target_conversation_id
      or source.request_fingerprint is distinct from fingerprint then
      raise exception 'message_idempotency_conflict' using errcode='23505';
    end if;
    -- Replay does not reauthorize today's names or recreate recalled work.
    return jsonb_build_object('message',atum.desktop_message_json(source.id),'replayed',true);
  end if;
  if target_reply_to_message_id is not null and not exists(select 1 from atum.messages m
    where m.id=target_reply_to_message_id and m.conversation_id=target_conversation_id and m.recalled_at is null) then
    raise exception 'invalid_mention' using errcode='22023';
  end if;
  -- Deterministic assistant lock order serializes enqueue with retirement.
  -- Validation below handles malformed IDs before any cast reaches this query.
  for item in select value from jsonb_array_elements(target_mentions->'targets') loop
    if jsonb_typeof(item) is distinct from 'object' or
      (select count(*) from jsonb_object_keys(item))<>4 or
      jsonb_typeof(item->'target') is distinct from 'object' or
      (select count(*) from jsonb_object_keys(item->'target'))<>2 or
      item->'target'->>'type' is distinct from 'assistant' then
      raise exception 'unsupported_target' using errcode='22023';
    end if;
    if coalesce(item->'target'->>'id','') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
      or jsonb_typeof(item->'revision') is distinct from 'number'
      or jsonb_typeof(item->'start_offset') is distinct from 'number'
      or jsonb_typeof(item->'end_offset') is distinct from 'number'
      or coalesce(item->>'revision','') !~ '^[1-9][0-9]{0,8}$'
      or coalesce(item->>'start_offset','') !~ '^[0-9]{1,5}$'
      or coalesce(item->>'end_offset','') !~ '^[0-9]{1,5}$' then
      raise exception 'invalid_mention' using errcode='22023';
    end if;
  end loop;
  perform a.id from atum.assistants a where a.id in
    (select (value->'target'->>'id')::uuid from jsonb_array_elements(target_mentions->'targets'))
    order by a.id for share;
  for item in select value from jsonb_array_elements(target_mentions->'targets') loop
    wanted_id:=(item->'target'->>'id')::uuid; wanted_revision:=(item->>'revision')::integer;
    start_pos:=(item->>'start_offset')::integer; end_pos:=(item->>'end_offset')::integer;
    select * into assistant from atum.assistants where id=wanted_id;
    if assistant.id is null or assistant.owner_user_id<>actor_user_id or assistant.status<>'active' then
      raise exception 'assistant_not_addressable' using errcode='42501';
    end if;
    if assistant.lifecycle_revision<>wanted_revision then raise exception 'stale_assistant' using errcode='22023'; end if;
    if start_pos<previous_end or end_pos<=start_pos or end_pos>char_length(btrim(target_content))
      or (start_pos>0 and substring(btrim(target_content) from start_pos for 1) !~ '[[:space:],.;:!?()]')
      or (end_pos<char_length(btrim(target_content)) and substring(btrim(target_content) from end_pos+1 for 1) !~ '[[:space:],.;:!?()]') then
      raise exception 'invalid_mention' using errcode='22023';
    end if;
    token:=substring(btrim(target_content) from start_pos+1 for end_pos-start_pos);
    if lower(token)<>lower('@'||assistant.display_name)
      and not (assistant.is_default and lower(token) in ('@atum','@trợ lý')) then
      raise exception 'invalid_mention' using errcode='22023';
    end if;
    previous_end:=end_pos;
  end loop;
  -- Request throttling shares the enqueue transaction. Replays above consume
  -- nothing; a validation/limit/insert failure rolls back every target unit.
  -- This is separate from the managed model's monetary reservation ledger.
  for wanted_id in select distinct (value->'target'->>'id')::uuid
    from jsonb_array_elements(target_mentions->'targets') loop
    select allowed into rate_allowed from atum.check_rate_limit('mention:'||actor_user_id::text,30,3600);
    if not coalesce(rate_allowed,false) then raise exception 'rate_limited' using errcode='P0001'; end if;
  end loop;
  insert into atum.messages(id,conversation_id,sender_type,sender_id,content,metadata,reply_to_message_id,client_message_id,request_fingerprint)
    values(target_message_id,target_conversation_id,'user',actor_user_id::text,btrim(target_content),
      jsonb_build_object('client_message_id',target_message_id,'locale',target_locale),
      target_reply_to_message_id,target_message_id,fingerprint) returning * into source;
  for item in select value from jsonb_array_elements(target_mentions->'targets') loop
    wanted_id:=(item->'target'->>'id')::uuid;
    select * into assistant from atum.assistants where id=wanted_id;
    start_pos:=(item->>'start_offset')::integer; end_pos:=(item->>'end_offset')::integer;
    insert into atum.message_mentions(message_id,conversation_id,mentioned_agent,owner_user_id,revision,
      start_offset,end_offset,source_version,mention_token,target_type,assistant_id)
      values(source.id,target_conversation_id,null,actor_user_id,assistant.lifecycle_revision,start_pos,end_pos,
        source.version,substring(source.content from start_pos+1 for end_pos-start_pos),'assistant',assistant.id);
    insert into atum.addressed_turn_jobs(source_message_id,conversation_id,user_id,target_type,assistant_id,
      target_revision,source_version,display_name,avatar)
      values(source.id,target_conversation_id,actor_user_id,'assistant',assistant.id,
        assistant.lifecycle_revision,source.version,assistant.display_name,assistant.avatar)
      on conflict(source_message_id,source_version,assistant_id) where target_type='assistant' do nothing;
  end loop;
  return jsonb_build_object('message',atum.desktop_message_json(source.id),'replayed',false);
end; $$;

-- Caller owns the source lock when invoking this predicate. It consults live
-- authority without taking locks in the opposite order to revocation writers.
create function atum_private.addressed_job_valid(job atum.addressed_turn_jobs)
returns boolean language sql stable security definer set search_path='' as $$
  select job.target_type='assistant'
    and atum_private.addressed_conversation_allowed(job.user_id,job.conversation_id)
    and exists(select 1 from atum.assistants a where a.id=job.assistant_id
      and a.owner_user_id=job.user_id and a.status='active')
    and exists(select 1 from atum.messages m where m.id=job.source_message_id
      and m.sender_type='user' and m.sender_id=job.user_id::text and m.conversation_id=job.conversation_id
      and m.version=job.source_version and m.recalled_at is null
      and (m.reply_to_message_id is null or exists(select 1 from atum.messages r
        where r.id=m.reply_to_message_id and r.conversation_id=m.conversation_id and r.recalled_at is null)))
    and exists(select 1 from atum.message_mentions mm join atum.messages m on m.id=mm.message_id
      where mm.message_id=job.source_message_id and mm.conversation_id=job.conversation_id
        and mm.target_type=job.target_type and mm.assistant_id=job.assistant_id
        and mm.owner_user_id=job.user_id and mm.source_version=job.source_version
        and mm.revision=job.target_revision
        and substring(m.content from mm.start_offset+1 for mm.end_offset-mm.start_offset)=mm.mention_token);
$$;

create function atum.claim_addressed_turn_jobs(target_user_id uuid,batch_size integer default 1,lease_seconds integer default 150)
returns setof atum.addressed_turn_jobs language plpgsql security definer set search_path='' as $$
declare candidate record; job atum.addressed_turn_jobs%rowtype; claimed integer:=0;
begin
  for candidate in select j.id,j.source_message_id from atum.addressed_turn_jobs j
    where j.user_id=target_user_id and (j.status='pending' or
      (j.status='processing' and j.lease_expires_at<=clock_timestamp()))
    order by j.next_attempt_at,j.created_at,j.id limit 32
  loop
    perform m.id from atum.messages m where m.id=candidate.source_message_id for update skip locked;
    if not found then continue; end if;
    select * into job from atum.addressed_turn_jobs where id=candidate.id for update;
    if job.status not in ('pending','processing') or (job.status='processing' and job.lease_expires_at>clock_timestamp()) then continue; end if;
    if not atum_private.addressed_job_valid(job) or job.attempts>=job.max_attempts then
      update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,
        last_error_code=case when job.attempts>=job.max_attempts then 'lease_expired' else 'mention_revoked' end,updated_at=now()
        where id=job.id;
      continue;
    end if;
    if job.next_attempt_at>now() then continue; end if;
    update atum.addressed_turn_jobs set status='processing',attempts=attempts+1,lease_token=gen_random_uuid(),
      lease_expires_at=clock_timestamp()+make_interval(secs=>greatest(30,least(coalesce(lease_seconds,150),300))),
      last_error_code=null,updated_at=now() where id=job.id returning * into job;
    return next job; claimed:=claimed+1;
    exit when claimed>=greatest(1,least(coalesce(batch_size,1),2));
  end loop;
end; $$;

create function atum.preflight_addressed_turn_job(target_job_id uuid,target_lease_token uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; content text;
begin
  perform m.id from atum.messages m join atum.addressed_turn_jobs j on j.source_message_id=m.id
    where j.id=target_job_id for update of m;
  select * into job from atum.addressed_turn_jobs where id=target_job_id for update;
  if not found or job.status<>'processing' or job.lease_token is distinct from target_lease_token
    or job.lease_expires_at<=clock_timestamp() then return null; end if;
  if not atum_private.addressed_job_valid(job) then
    update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,
      last_error_code='mention_revoked',updated_at=now() where id=job.id;
    return null;
  end if;
  select m.content into content from atum.messages m where m.id=job.source_message_id;
  return jsonb_build_object('content',content);
end; $$;

create function atum.fail_addressed_turn_job(target_job_id uuid,target_lease_token uuid,error_code text,retryable boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; terminal boolean;
begin
  perform m.id from atum.messages m join atum.addressed_turn_jobs j on j.source_message_id=m.id
    where j.id=target_job_id for update of m;
  select * into job from atum.addressed_turn_jobs where id=target_job_id for update;
  if not found or job.status<>'processing' or job.lease_token is distinct from target_lease_token
    or job.lease_expires_at<=clock_timestamp() then return null; end if;
  terminal:=not coalesce(retryable,false) or job.attempts>=job.max_attempts or not atum_private.addressed_job_valid(job);
  update atum.addressed_turn_jobs set status=case when terminal then 'dead_lettered' else 'pending' end,
    lease_token=null,lease_expires_at=null,last_error_code=left(coalesce(error_code,'provider_failed'),64),
    next_attempt_at=now()+make_interval(secs=>least(60,5*job.attempts)),updated_at=now() where id=job.id;
  return jsonb_build_object('state',case when terminal then 'dead_lettered' else 'pending' end);
end; $$;

create function atum.persist_addressed_turn_reply(target_job_id uuid,target_lease_token uuid,target_reply_id uuid,reply_text text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; reply_id uuid;
begin
  perform m.id from atum.messages m join atum.addressed_turn_jobs j on j.source_message_id=m.id
    where j.id=target_job_id for update of m;
  select * into job from atum.addressed_turn_jobs where id=target_job_id for update;
  if not found then return null; end if;
  if job.status='completed' then return jsonb_build_object('state','completed','reply_id',job.terminal_reply_id,'deduplicated',true); end if;
  if job.status<>'processing' or job.lease_token is distinct from target_lease_token or job.lease_expires_at<=clock_timestamp() then return null; end if;
  if not atum_private.addressed_job_valid(job) then
    update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,
      last_error_code='mention_revoked',updated_at=now() where id=job.id;
    return jsonb_build_object('state','dead_lettered','error_code','mention_revoked');
  end if;
  if target_reply_id is null or reply_text is null or char_length(btrim(reply_text)) not between 1 and 50000 then
    raise exception 'invalid_reply' using errcode='22023';
  end if;
  insert into atum.messages(id,conversation_id,sender_type,sender_id,content,reply_to_message_id,metadata)
    values(target_reply_id,job.conversation_id,'assistant',job.assistant_id::text,btrim(reply_text),job.source_message_id,
      jsonb_build_object('addressed_job_id',job.id,'mention_job_id',job.id,'mention_message_id',job.source_message_id,
        'turn_id',job.source_message_id,'dispatch_job_id',job.id,'assistant_of',job.user_id,
        'assistant_identity',jsonb_build_object('id',job.assistant_id,'owner_user_id',job.user_id,
          'display_name',job.display_name,'avatar',job.avatar,'revision',job.target_revision))) returning id into reply_id;
  update atum.addressed_turn_jobs set status='completed',terminal_reply_id=reply_id,lease_token=null,lease_expires_at=null,
    completed_at=now(),updated_at=now(),last_error_code=null where id=job.id;
  return jsonb_build_object('state','completed','reply_id',reply_id,'deduplicated',false);
end; $$;

-- Revocations serialize source->job and mark work permanently terminal. No
-- restore/rejoin/unblock can recreate jobs that were authorized before it.
create function atum_private.revoke_addressed_source(source_id uuid,reason text,target_assistant_id uuid default null)
returns void language plpgsql security definer set search_path='' as $$
begin
  perform id from atum.messages where id=source_id for update;
  update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,
    last_error_code=reason,updated_at=now() where source_message_id=source_id and status in ('pending','processing')
      and (target_assistant_id is null or assistant_id=target_assistant_id);
end; $$;
create function atum_private.addressed_source_changed()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if new.content is distinct from old.content or new.version is distinct from old.version
    or new.recalled_at is distinct from old.recalled_at then
    perform atum_private.revoke_addressed_source(new.id,'mention_revoked');
  end if;
  return new;
end; $$;
create trigger addressed_source_changed after update of content,version,recalled_at on atum.messages
  for each row execute function atum_private.addressed_source_changed();

create function atum_private.addressed_authority_changed()
returns trigger language plpgsql security definer set search_path='' as $$
declare source_id uuid; conversation_id uuid;
begin
  if tg_table_name='assistants' then
    if new.status='active' and new.owner_user_id is not distinct from old.owner_user_id then return new; end if;
    for source_id in select distinct source_message_id from atum.addressed_turn_jobs
      where assistant_id=old.id and status in ('pending','processing') order by source_message_id loop
      perform atum_private.revoke_addressed_source(source_id,'assistant_retired',old.id);
    end loop;
  elsif tg_table_name='conversation_participants' then
    if tg_op='UPDATE' and new.conversation_id=old.conversation_id and new.user_id is not distinct from old.user_id
      and new.participant_type=old.participant_type then return new; end if;
    perform pg_advisory_xact_lock(hashtextextended('addressed-conversation:'||old.conversation_id::text,0));
    for source_id in select distinct j.source_message_id from atum.addressed_turn_jobs j
      where j.conversation_id=old.conversation_id and status in ('pending','processing') order by source_message_id loop
      perform atum_private.revoke_addressed_source(source_id,'membership_revoked');
    end loop;
  elsif tg_table_name='blocks' then
    for conversation_id in select distinct p.conversation_id from atum.conversation_participants p
      join atum.conversation_participants q on q.conversation_id=p.conversation_id
      where p.user_id=new.blocker_user_id and q.user_id=new.blocked_user_id order by p.conversation_id loop
      perform pg_advisory_xact_lock(hashtextextended('addressed-conversation:'||conversation_id::text,0));
    end loop;
    for source_id in select distinct j.source_message_id from atum.addressed_turn_jobs j
      where j.status in ('pending','processing') and j.user_id in (new.blocker_user_id,new.blocked_user_id)
      and atum.conversation_has_block(j.conversation_id,j.user_id) order by j.source_message_id loop
      perform atum_private.revoke_addressed_source(source_id,'conversation_blocked');
    end loop;
  elsif tg_table_name='account_memberships' then
    if new.status='active' and new.user_id is not distinct from old.user_id then return new; end if;
    for conversation_id in select p.conversation_id from atum.conversation_participants p
      where p.user_id=old.user_id order by p.conversation_id loop
      perform pg_advisory_xact_lock(hashtextextended('addressed-conversation:'||conversation_id::text,0));
    end loop;
    for source_id in select distinct source_message_id from atum.addressed_turn_jobs
      where user_id=old.user_id and status in ('pending','processing') order by source_message_id loop
      perform atum_private.revoke_addressed_source(source_id,'membership_revoked');
    end loop;
  end if;
  if tg_op='DELETE' then return old; end if;
  return new;
end; $$;
create trigger addressed_assistant_revocation after update of status,owner_user_id on atum.assistants
  for each row execute function atum_private.addressed_authority_changed();
create trigger addressed_participant_revocation after delete or update on atum.conversation_participants
  for each row execute function atum_private.addressed_authority_changed();
create trigger addressed_block_revocation after insert or update on atum.blocks
  for each row execute function atum_private.addressed_authority_changed();
create trigger addressed_account_revocation after update of status,user_id on atum.account_memberships
  for each row execute function atum_private.addressed_authority_changed();

-- Wrap the existing immutable allowlist; this forward-only name is internal.
-- Preserve every legacy metadata field without copying its implementation.
alter function atum.desktop_message_metadata_json(jsonb) rename to desktop_message_metadata_0083_json;
create function atum.desktop_message_metadata_json(source jsonb)
returns jsonb language sql immutable set search_path='' as $$
  select nullif(coalesce(atum.desktop_message_metadata_0083_json(source),'{}'::jsonb)
    || case when jsonb_typeof(source->'assistant_identity')='object' then
      jsonb_build_object('assistant_identity',(select coalesce(jsonb_object_agg(key,value),'{}'::jsonb)
        from jsonb_each(source->'assistant_identity') where key in ('id','owner_user_id','display_name','avatar','revision')))
      else '{}'::jsonb end
    || case when jsonb_typeof(source->'target_dispatches')='array' then
      jsonb_build_object('target_dispatches',(select coalesce(jsonb_agg(projected),'[]'::jsonb) from (
        select (select coalesce(jsonb_object_agg(key,value),'{}'::jsonb) from jsonb_each(case when jsonb_typeof(entry.value)='object' then entry.value else '{}'::jsonb end)
          where key in ('target_type','target_id','display_name','avatar','revision','job_id','state','error_code','reply_id')) as projected
        from jsonb_array_elements(source->'target_dispatches') with ordinality entry(value,position)
        where jsonb_typeof(entry.value)='object' and position<=8 order by position) rows)) else '{}'::jsonb end,'{}'::jsonb);
$$;

revoke all on function atum_private.addressed_conversation_allowed(uuid,uuid) from public,anon,authenticated,service_role;
revoke all on function atum_private.addressed_refresh_source() from public,anon,authenticated,service_role;
revoke all on function atum_private.addressed_job_valid(atum.addressed_turn_jobs) from public,anon,authenticated,service_role;
revoke all on function atum_private.revoke_addressed_source(uuid,text,uuid) from public,anon,authenticated,service_role;
revoke all on function atum_private.addressed_source_changed() from public,anon,authenticated,service_role;
revoke all on function atum_private.addressed_authority_changed() from public,anon,authenticated,service_role;
revoke all on function atum.desktop_mention_targets(uuid,uuid) from public,anon,authenticated,service_role;
revoke all on function atum.desktop_enqueue_addressed_message(uuid,uuid,uuid,text,text,jsonb,uuid) from public,anon,authenticated,service_role;
revoke all on function atum.claim_addressed_turn_jobs(uuid,integer,integer) from public,anon,authenticated,service_role;
revoke all on function atum.preflight_addressed_turn_job(uuid,uuid) from public,anon,authenticated,service_role;
revoke all on function atum.fail_addressed_turn_job(uuid,uuid,text,boolean) from public,anon,authenticated,service_role;
revoke all on function atum.persist_addressed_turn_reply(uuid,uuid,uuid,text) from public,anon,authenticated,service_role;
revoke all on function atum.desktop_message_metadata_json(jsonb) from public,anon,authenticated,service_role;
grant execute on function atum.desktop_mention_targets(uuid,uuid),
  atum.desktop_enqueue_addressed_message(uuid,uuid,uuid,text,text,jsonb,uuid),
  atum.claim_addressed_turn_jobs(uuid,integer,integer), atum.preflight_addressed_turn_job(uuid,uuid),
  atum.fail_addressed_turn_job(uuid,uuid,text,boolean), atum.persist_addressed_turn_reply(uuid,uuid,uuid,text),
  atum.desktop_message_metadata_json(jsonb) to service_role;
