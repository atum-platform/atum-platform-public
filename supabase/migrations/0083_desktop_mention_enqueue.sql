-- Desktop assistant mentions.
--
-- 0071 built the durable mention queue but exposed only
-- `atum.enqueue_mention_message`, which derives its caller from `auth.uid()`
-- and is granted to `authenticated`. The desktop plane authenticates with a
-- bearer token and reaches the database through the service role with an
-- explicit actor, so it could not call that function at all. This migration
-- factors the rule into one caller-explicit body and adds the service-role
-- entry point, exactly as 0077 did for handle rename.
--
-- No rule changes: validation, participant checks, idempotency, the loop fence
-- on sender_type, and the emitted `mention_dispatch` metadata are the 0071
-- behaviour, moved verbatim.

-- Consent is the exact token a participant sent, not a mutable assistant-name
-- lookup.  A later rename must not withdraw a valid mention, while an edit or
-- recall must.  These columns remain internal and are never projected.
alter table atum.message_mentions
  add column source_version integer,
  add column mention_token text;

-- Rows created by 0071 do not prove that the text at the stored span is still
-- the exact text that originally authorized a model turn. Preserve completed
-- history, but retire every unfinished legacy job instead of manufacturing
-- consent from today's mutable message. The operator replay ceiling makes that
-- retirement durable. All historical entity rows still receive a complete
-- shape for diagnostics before the columns become mandatory for new writes.
with retired as (
  update atum.specialist_turn_jobs job
  set status = 'failed',
      lease_token = null,
      lease_expires_at = null,
      last_error_code = 'mention_contract_upgraded',
      dead_lettered_at = coalesce(job.dead_lettered_at, now()),
      operator_replay_count = 100,
      updated_at = now()
  where job.mention_agent is not null
    and job.status <> 'completed'
  returning job.source_message_id
)
update atum.messages message
set metadata = jsonb_set(
  message.metadata,
  '{mention_dispatch}',
  coalesce(message.metadata -> 'mention_dispatch', '{}'::jsonb)
    || jsonb_build_object(
      'state', 'dead_lettered',
      'error_code', 'mention_contract_upgraded'
    ),
  true
)
from retired
where message.id = retired.source_message_id;

update atum.message_mentions mention
set source_version = message.version,
    mention_token = substring(
      message.content
      from mention.start_offset + 1
      for mention.end_offset - mention.start_offset
    )
from atum.messages message
where message.id = mention.message_id;

alter table atum.message_mentions
  alter column source_version set not null,
  alter column mention_token set not null;

create function atum.enqueue_mention_message_for(
  caller uuid,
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
  app_row atum.apps%rowtype;
  existing atum.messages%rowtype;
  job_id uuid := gen_random_uuid();
  owner_assistant_name text;
  mention_token text;
  source_version integer;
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
  select h.assistant_name into owner_assistant_name from atum.handles h where h.user_id=target_owner_user_id;
  -- The span is a Unicode-code-point token. It must be a complete custom
  -- assistant name (with or without @) or the universal Trợ lý fallback, with
  -- the same boundary grammar the client uses. This keeps desktop's opaque
  -- span honest without a second name parser in the desktop route.
  if target_end_offset > char_length(btrim(target_content))
    or (target_start_offset > 0 and substring(btrim(target_content) from target_start_offset for 1) !~ '[[:space:],.;:!?()]')
    or (target_end_offset < char_length(btrim(target_content)) and substring(btrim(target_content) from target_end_offset + 1 for 1) !~ '[[:space:],.;:!?()]') then
    raise exception 'invalid_mention' using errcode='22023';
  end if;
  mention_token := substring(btrim(target_content) from target_start_offset + 1 for target_end_offset - target_start_offset);
  if not (
    lower(mention_token) in (lower('Trợ lý'), lower('@Trợ lý'))
    -- Desktop presents a stable product label rather than exposing each
    -- account's configurable assistant name. It may address only the caller's
    -- own assistant, so browser participant-name routing remains unambiguous.
    or (target_owner_user_id = caller and lower(mention_token) in ('atum', '@atum'))
    or (owner_assistant_name is not null and lower(mention_token) in (lower(owner_assistant_name), lower('@' || owner_assistant_name)))
  ) then raise exception 'invalid_mention' using errcode='22023'; end if;
  -- Same-conversation reply scope, matching `atum.desktop_send_message` and
  -- the web mention path.
  if target_reply_to_message_id is not null and not exists(
    select 1 from atum.messages m where m.id=target_reply_to_message_id
      and m.conversation_id=target_conversation_id) then
    raise exception 'invalid_mention' using errcode='22023';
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
  select m.version into source_version from atum.messages m where m.id=target_message_id;
  insert into atum.message_mentions(message_id,conversation_id,mentioned_agent,owner_user_id,revision,start_offset,end_offset,source_version,mention_token)
    values(target_message_id,target_conversation_id,target_mentioned_agent,target_owner_user_id,target_revision,target_start_offset,target_end_offset,source_version,mention_token)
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

-- The 0071 cookie-session entry point keeps its signature and its
-- `authenticated` grant; only its body now delegates, so the two entry points
-- cannot drift apart.
create or replace function atum.enqueue_mention_message(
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
begin
  return atum.enqueue_mention_message_for((select auth.uid()), target_message_id, target_conversation_id,
    target_content, target_locale, target_mentioned_agent, target_owner_user_id, target_revision,
    target_start_offset, target_end_offset, target_reply_to_message_id);
end; $$;

-- Desktop bearer plane. The actor is verified by `authorizeDesktop` before the
-- service role reaches this function; the owner is still checked against the
-- conversation, so a caller cannot address an assistant outside the thread.
create function atum.desktop_enqueue_mention_message(
  actor_user_id uuid,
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
  enqueued jsonb;
begin
  enqueued := atum.enqueue_mention_message_for(actor_user_id, target_message_id, target_conversation_id,
    target_content, target_locale, target_mentioned_agent, target_owner_user_id, target_revision,
    target_start_offset, target_end_offset, target_reply_to_message_id);
  -- Same envelope as `atum.desktop_send_message`, so the desktop's existing
  -- send parser reads a mentioned message exactly like any other.
  return jsonb_build_object(
    'message', atum.desktop_message_json((enqueued->>'message_id')::uuid),
    'replayed', not (enqueued->>'created')::boolean
  );
end; $$;

revoke all on function atum.enqueue_mention_message_for(uuid,uuid,uuid,text,text,text,uuid,integer,integer,integer,uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum.desktop_enqueue_mention_message(uuid,uuid,uuid,text,text,text,uuid,integer,integer,integer,uuid)
  from public, anon, authenticated, service_role;
grant execute on function atum.desktop_enqueue_mention_message(uuid,uuid,uuid,text,text,text,uuid,integer,integer,integer,uuid)
  to service_role;
-- `enqueue_mention_message_for` stays unreachable: both wrappers are definers.


-- `atum.desktop_message_metadata_json` is the server-owned allowlist the
-- desktop message projection runs every message through. It did not carry
-- `mention_dispatch`, so a mentioned message reached the client with the
-- dispatch state stripped: the transcript could never show "Atum is replying",
-- and a client that gates recovery on an unfinished dispatch would never see
-- one. The keys below are exactly the ones the desktop parser allowlists.
create or replace function atum.desktop_message_metadata_json(source jsonb)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select nullif(
    case when pg_catalog.jsonb_typeof(source -> 'specialist_dispatch') = 'object' then
      pg_catalog.jsonb_build_object('specialist_dispatch', (
        select coalesce(pg_catalog.jsonb_object_agg(entry.key, entry.value), '{}'::jsonb)
        from pg_catalog.jsonb_each(source -> 'specialist_dispatch') entry
        where entry.key in ('state', 'specialist', 'error_code')
      )) else '{}'::jsonb end
    || case when pg_catalog.jsonb_typeof(source -> 'mention_dispatch') = 'object' then
      pg_catalog.jsonb_build_object('mention_dispatch', (
        select coalesce(pg_catalog.jsonb_object_agg(entry.key, entry.value), '{}'::jsonb)
        from pg_catalog.jsonb_each(source -> 'mention_dispatch') entry
        where entry.key in ('agent', 'error_code', 'job_id', 'reply_id', 'revision', 'state')
      )) else '{}'::jsonb end
    || case when pg_catalog.jsonb_typeof(source -> 'andy_memory') = 'object' then
      pg_catalog.jsonb_build_object('andy_memory', (
        select coalesce(pg_catalog.jsonb_object_agg(entry.key, entry.value), '{}'::jsonb)
        from pg_catalog.jsonb_each(source -> 'andy_memory') entry
        where entry.key in ('v', 'outcome', 'used')
      )) else '{}'::jsonb end
    || case when pg_catalog.jsonb_typeof(source -> 'agent_session') = 'object' then
      pg_catalog.jsonb_build_object('agent_session', (
        select coalesce(pg_catalog.jsonb_object_agg(entry.key, entry.value), '{}'::jsonb)
        from pg_catalog.jsonb_each(source -> 'agent_session') entry
        where entry.key in ('session_id', 'request_id', 'state')
      )) else '{}'::jsonb end
    || case when pg_catalog.jsonb_array_length(
      coalesce(atum.desktop_resource_refs_json(source -> 'resource_refs'), '[]'::jsonb)
    ) > 0 then
      pg_catalog.jsonb_build_object('resource_refs', atum.desktop_resource_refs_json(source -> 'resource_refs'))
      else '{}'::jsonb end,
    '{}'::jsonb
  );
$$;

comment on function atum.desktop_message_metadata_json(jsonb) is
  'Server-owned desktop metadata allowlist: specialist and mention dispatch, memory outcome, agent session, and bounded URL-free artifact references.';

-- A retryable mention failure had no safe primitive. `fail_specialist_turn_job`
-- writes `{specialist_dispatch}`, which is SQL NULL on a mention message, so
-- `jsonb_set` yields NULL and the NOT NULL metadata column rejects the update:
-- the whole RPC rolls back and the job stays `processing` until its lease
-- expires. This is the mention-shaped equivalent, and it reports only states
-- the client vocabulary defines.
create function atum.fail_mention_turn_job(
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
  next_status text;
  normalized text := left(coalesce(nullif(error_code, ''), 'turn_failed'), 100);
begin
  update atum.specialist_turn_jobs job
  set status = case when retryable and job.attempts < job.max_attempts then 'pending' else 'failed' end,
      next_attempt_at = case when retryable and job.attempts < job.max_attempts
        then now() + make_interval(secs => 15 * job.attempts * job.attempts)
        else job.next_attempt_at end,
      dead_lettered_at = case when retryable and job.attempts < job.max_attempts then null else now() end,
      lease_token = null, lease_expires_at = null, updated_at = now(),
      last_error_code = normalized
  where job.id = target_job_id and job.mention_agent is not null
    and job.status = 'processing' and job.lease_token = target_lease_token
  returning job.source_message_id, job.status into source_id, next_status;
  if source_id is null then return false; end if;

  update atum.messages message
  set metadata = jsonb_set(
    message.metadata,
    '{mention_dispatch}',
    (message.metadata -> 'mention_dispatch') || jsonb_build_object(
      -- `failed` is not in the client vocabulary; a terminal mention failure is
      -- surfaced as dead_lettered, which the transcript already renders.
      'state', case when next_status = 'pending' then 'pending' else 'dead_lettered' end,
      'error_code', normalized
    ),
    true
  ) where message.id = source_id;
  return true;
end;
$$;

revoke all on function atum.fail_mention_turn_job(uuid, uuid, text, boolean)
  from public, anon, authenticated, service_role;
grant execute on function atum.fail_mention_turn_job(uuid, uuid, text, boolean) to service_role;

-- Claim only work whose consent is still live. Invalid jobs are terminally
-- marked here so a preflight failure cannot spin forever. The executor repeats
-- the same checks immediately before reserving, and persistence repeats them
-- under the locked job below to close the provider-response race.
create or replace function atum.claim_mention_turn_jobs(target_user_id uuid, batch_size integer default 3, lease_seconds integer default 150)
returns setof atum.specialist_turn_jobs language plpgsql security definer set search_path = '' as $$
begin
  update atum.specialist_turn_jobs j set status='failed',last_error_code='lease_expired',dead_lettered_at=now(),
    lease_token=null,lease_expires_at=null,updated_at=now()
  where j.mention_agent is not null and j.user_id=target_user_id and j.status='processing'
    and j.lease_expires_at<now() and j.attempts>=j.max_attempts;

  -- Preserve 0071's machine-readable membership failure. Source edits,
  -- recalls and blocks revoke this particular mention, while participant
  -- removal revokes the conversation membership that authorized it.
  with invalid_membership as (
    update atum.specialist_turn_jobs j set status='failed',last_error_code='membership_revoked',dead_lettered_at=now(),
      lease_token=null,lease_expires_at=null,updated_at=now()
    where j.mention_agent is not null and j.user_id=target_user_id and j.status in ('pending','processing') and (
      not exists(select 1 from atum.conversation_participants p where p.conversation_id=j.conversation_id
        and p.participant_type='user' and p.user_id=j.user_id)
      or not exists(select 1 from atum.conversation_participants p where p.conversation_id=j.conversation_id
        and p.participant_type='user' and p.user_id=j.mention_owner_user_id)
    ) returning j.source_message_id
  ) update atum.messages m set metadata=jsonb_set(m.metadata,'{mention_dispatch}',
    (m.metadata->'mention_dispatch')||jsonb_build_object('state','dead_lettered','error_code','membership_revoked'),true)
  from invalid_membership where m.id=invalid_membership.source_message_id;

  with invalid_mention as (
    update atum.specialist_turn_jobs j set status='failed',last_error_code='mention_revoked',dead_lettered_at=now(),
      lease_token=null,lease_expires_at=null,updated_at=now()
    where j.mention_agent is not null and j.user_id=target_user_id and j.status in ('pending','processing') and (
      atum.conversation_has_block(j.conversation_id,j.user_id)
      or not exists(select 1 from atum.messages m join atum.message_mentions mm on mm.message_id=m.id
          and mm.conversation_id=j.conversation_id and mm.mentioned_agent=j.mention_agent
          and mm.owner_user_id=j.mention_owner_user_id and mm.revision=j.mention_revision
        where m.id=j.source_message_id and m.recalled_at is null and m.version=mm.source_version
          and substring(m.content from mm.start_offset + 1 for mm.end_offset-mm.start_offset)=mm.mention_token)
    ) returning j.source_message_id
  ) update atum.messages m set metadata=jsonb_set(m.metadata,'{mention_dispatch}',
    (m.metadata->'mention_dispatch')||jsonb_build_object('state','dead_lettered','error_code','mention_revoked'),true)
  from invalid_mention where m.id=invalid_mention.source_message_id;

  return query with candidates as materialized (
    select j.id from atum.specialist_turn_jobs j
    where j.mention_agent is not null and j.user_id=target_user_id and ((j.status='pending' and j.next_attempt_at<=now())
      or (j.status='processing' and j.lease_expires_at<now() and j.attempts<j.max_attempts))
    order by j.next_attempt_at,j.created_at for update skip locked limit greatest(1,least(batch_size,1))
  ) update atum.specialist_turn_jobs j set status='processing',attempts=j.attempts+1,
    lease_token=gen_random_uuid(),lease_expires_at=now()+make_interval(secs=>greatest(30,least(lease_seconds,300))),
    updated_at=now(),last_error_code=null from candidates where j.id=candidates.id returning j.*;
end; $$;

-- Authoritative final gate: a response is never persisted after an edit,
-- recall, participant removal, either-direction block, stale token/span, or
-- invalid reply target. The mention entity is scoped to every durable job
-- discriminator, so another mention on the same message cannot authorize it.
create or replace function atum.persist_mention_turn_reply(target_job_id uuid,target_lease_token uuid,target_reply_id uuid,reply_text text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  j atum.specialist_turn_jobs%rowtype;
  reply_id uuid;
  source_recalled timestamptz;
  source_content text;
  source_version integer;
  mention_start integer;
  mention_end integer;
  mention_token text;
  reply_target uuid;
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
  select m.recalled_at,m.content,m.version,mm.start_offset,mm.end_offset,mm.mention_token,m.reply_to_message_id
    into source_recalled,source_content,source_version,mention_start,mention_end,mention_token,reply_target
    from atum.messages m join atum.message_mentions mm on mm.message_id=m.id
      and mm.conversation_id=j.conversation_id and mm.mentioned_agent=j.mention_agent
      and mm.owner_user_id=j.mention_owner_user_id and mm.revision=j.mention_revision
    where m.id=j.source_message_id;
  if not exists(select 1 from atum.conversation_participants p where p.conversation_id=j.conversation_id
      and p.participant_type='user' and p.user_id=j.user_id)
    or not exists(select 1 from atum.conversation_participants p where p.conversation_id=j.conversation_id
      and p.participant_type='user' and p.user_id=j.mention_owner_user_id) then
    perform atum.dead_letter_mention_turn_job(j.id,j.lease_token,'membership_revoked');
    return jsonb_build_object('state','dead_lettered','error_code','membership_revoked');
  end if;
  if source_content is null or source_recalled is not null or source_version is distinct from (
      select mm.source_version from atum.message_mentions mm where mm.message_id=j.source_message_id
        and mm.conversation_id=j.conversation_id and mm.mentioned_agent=j.mention_agent
        and mm.owner_user_id=j.mention_owner_user_id and mm.revision=j.mention_revision)
    or substring(source_content from mention_start + 1 for mention_end-mention_start) is distinct from mention_token
    or atum.conversation_has_block(j.conversation_id,j.user_id)
    or (reply_target is not null and not exists(select 1 from atum.messages r where r.id=reply_target and r.conversation_id=j.conversation_id)) then
    perform atum.dead_letter_mention_turn_job(j.id,j.lease_token,'mention_revoked');
    return jsonb_build_object('state','dead_lettered','error_code','mention_revoked');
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
