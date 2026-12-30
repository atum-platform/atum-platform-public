-- Consent-scoped shared memory and explicit, one-shot specialist handoffs.

alter table atum.memory_entries
  add column promotion_key text;

create unique index memory_entries_app_promotion_unique
  on atum.memory_entries (user_id, source_app_id, promotion_key)
  where promotion_key is not null;

alter table atum.introductions
  add column declined_at timestamptz,
  add column from_app_id uuid references atum.apps (id),
  add column to_app_id uuid references atum.apps (id),
  add column source_turn_id uuid,
  add column offer_message_id uuid references atum.messages (id) on delete set null,
  add column target_conversation_id uuid references atum.conversations (id) on delete set null,
  add column requested_categories atum.memory_category[] not null default '{}'::atum.memory_category[],
  add column memory_opt_in boolean,
  add column memory_consent_at timestamptz;

update atum.introductions introduction
set from_app_id = coalesce(
      (select app.id from atum.apps app where app.slug = lower(introduction.from_specialist)),
      '00000000-0000-4000-8000-000000000099'::uuid
    ),
    to_app_id = coalesce(
      (select app.id from atum.apps app where app.slug = lower(introduction.to_specialist)),
      '00000000-0000-4000-8000-000000000099'::uuid
    );

alter table atum.introductions
  alter column from_app_id set not null,
  alter column to_app_id set not null,
  add constraint introductions_distinct_apps check (from_app_id <> to_app_id);

create unique index introductions_turn_target_unique
  on atum.introductions (source_turn_id, to_app_id)
  where source_turn_id is not null;

create table atum.app_memory_grants (
  user_id uuid not null references auth.users (id) on delete cascade,
  app_id uuid not null references atum.apps (id) on delete cascade,
  category atum.memory_category not null,
  sensitivity_ceiling atum.memory_sensitivity not null default 'normal',
  grant_version integer not null default 1 check (grant_version > 0),
  granted_at timestamptz not null default now(),
  revoked_at timestamptz,
  primary key (user_id, app_id, category)
);

create table atum.memory_accesses (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  entry_id uuid not null,
  source_app_id uuid not null references atum.apps (id),
  target_app_id uuid not null references atum.apps (id),
  category atum.memory_category not null,
  turn_id uuid not null,
  job_id uuid not null,
  grant_version integer not null check (grant_version > 0),
  read_at timestamptz not null default now(),
  unique (entry_id, target_app_id, turn_id)
);

create table atum.specialist_handoff_packets (
  id uuid primary key default gen_random_uuid(),
  introduction_id uuid not null unique references atum.introductions (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  target_app_id uuid not null references atum.apps (id),
  conversation_id uuid not null references atum.conversations (id) on delete cascade,
  preamble text not null check (char_length(trim(preamble)) between 1 and 2000),
  memory_opt_in boolean not null default false,
  memory_snapshot jsonb not null default '[]'::jsonb check (jsonb_typeof(memory_snapshot) = 'array'),
  status text not null default 'pending' check (status in ('pending', 'consumed', 'expired')),
  claimed_turn_id uuid,
  created_at timestamptz not null default now(),
  consumed_at timestamptz,
  consumed_turn_id uuid,
  expires_at timestamptz,
  check ((status = 'consumed') = (consumed_at is not null and consumed_turn_id is not null))
);

create index specialist_handoff_packets_pending_idx
  on atum.specialist_handoff_packets (conversation_id, target_app_id, created_at)
  where status = 'pending';

alter table atum.specialist_turn_jobs
  add column context_snapshot jsonb not null default '{}'::jsonb
  check (jsonb_typeof(context_snapshot) = 'object');

alter table atum.app_memory_grants enable row level security;
alter table atum.memory_accesses enable row level security;
alter table atum.specialist_handoff_packets enable row level security;

create policy "users inspect own memory grants"
  on atum.app_memory_grants for select
  using ((select auth.uid()) = user_id);
create policy "users inspect own memory accesses"
  on atum.memory_accesses for select
  using ((select auth.uid()) = user_id);

revoke all on atum.app_memory_grants, atum.memory_accesses, atum.specialist_handoff_packets
  from public, anon, authenticated;
grant select on atum.app_memory_grants, atum.memory_accesses to authenticated;
grant all on atum.app_memory_grants, atum.memory_accesses, atum.specialist_handoff_packets
  to service_role;

create function atum.set_app_memory_grant(
  owner_id uuid,
  target_app_slug text,
  target_category text,
  target_ceiling text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  resolved_app_id uuid;
  category_value atum.memory_category;
  ceiling_value atum.memory_sensitivity;
  grant_row atum.app_memory_grants%rowtype;
begin
  select app.id into resolved_app_id from atum.apps app
  where app.slug = lower(trim(target_app_slug)) and app.status = 'active';
  if resolved_app_id is null then raise exception 'invalid_memory_app' using errcode = '22023'; end if;
  begin
    category_value := target_category::atum.memory_category;
  exception when invalid_text_representation then
    raise exception 'invalid_memory_category' using errcode = '22023';
  end;

  if target_ceiling is null then
    update atum.app_memory_grants grant_entry
    set revoked_at = coalesce(grant_entry.revoked_at, now()),
        grant_version = case when grant_entry.revoked_at is null then grant_entry.grant_version + 1 else grant_entry.grant_version end
    where grant_entry.user_id = owner_id and grant_entry.app_id = resolved_app_id and grant_entry.category = category_value
    returning * into grant_row;
    return jsonb_build_object(
      'app_id', resolved_app_id,
      'app_slug', lower(trim(target_app_slug)),
      'category', category_value,
      'state', 'revoked',
      'grant_version', coalesce(grant_row.grant_version, 0)
    );
  end if;

  begin
    ceiling_value := target_ceiling::atum.memory_sensitivity;
  exception when invalid_text_representation then
    raise exception 'invalid_memory_sensitivity' using errcode = '22023';
  end;

  insert into atum.app_memory_grants as grant_entry (
    user_id, app_id, category, sensitivity_ceiling, grant_version, granted_at, revoked_at
  ) values (
    owner_id, resolved_app_id, category_value, ceiling_value, 1, now(), null
  ) on conflict (user_id, app_id, category) do update
  set sensitivity_ceiling = excluded.sensitivity_ceiling,
      grant_version = case
        when grant_entry.revoked_at is not null
          or grant_entry.sensitivity_ceiling is distinct from excluded.sensitivity_ceiling
        then grant_entry.grant_version + 1
        else grant_entry.grant_version
      end,
      granted_at = case
        when grant_entry.revoked_at is not null
          or grant_entry.sensitivity_ceiling is distinct from excluded.sensitivity_ceiling
        then now()
        else grant_entry.granted_at
      end,
      revoked_at = null
  returning * into grant_row;

  return jsonb_build_object(
    'app_id', resolved_app_id,
    'app_slug', lower(trim(target_app_slug)),
    'category', grant_row.category,
    'sensitivity_ceiling', grant_row.sensitivity_ceiling,
    'state', 'granted',
    'grant_version', grant_row.grant_version,
    'granted_at', grant_row.granted_at
  );
end;
$$;

create function atum.load_specialist_turn_context(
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
  memory_row record;
  packet atum.specialist_handoff_packets%rowtype;
  introduction atum.introductions%rowtype;
  memory_entries jsonb := '[]'::jsonb;
  memory_snapshot jsonb := '[]'::jsonb;
  handoff jsonb := 'null'::jsonb;
  was_truncated boolean := false;
begin
  select * into job from atum.specialist_turn_jobs candidate
  where candidate.id = target_job_id
    and candidate.status = 'processing'
    and candidate.lease_token = target_lease_token
    and candidate.lease_expires_at > now()
  for update;
  if job.id is null then return null; end if;

  for memory_row in
    select memory.id, memory.content, memory.category, memory.sensitivity,
           memory.source_app_id, memory.source_specialist, memory.source_kind,
           memory.source_date, grant_entry.grant_version
    from atum.memory_entries memory
    join atum.app_memory_grants grant_entry
      on grant_entry.user_id = memory.user_id
      and grant_entry.app_id = job.app_id
      and grant_entry.category = memory.category
      and grant_entry.revoked_at is null
      and (memory.sensitivity = 'normal' or grant_entry.sensitivity_ceiling = 'sensitive')
    where memory.user_id = job.user_id and memory.source_app_id <> job.app_id
    order by memory.created_at desc, memory.id desc
    limit 51
    for share of memory, grant_entry
  loop
    if jsonb_array_length(memory_entries) >= 50 then
      was_truncated := true;
      exit;
    end if;
    memory_entries := memory_entries || jsonb_build_array(jsonb_build_object(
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
    ));
    memory_snapshot := memory_snapshot || jsonb_build_array(jsonb_build_object(
      'entry_id', memory_row.id,
      'category', memory_row.category,
      'grant_version', memory_row.grant_version
    ));
    insert into atum.memory_accesses (
      user_id, entry_id, source_app_id, target_app_id, category, turn_id, job_id, grant_version
    ) values (
      job.user_id, memory_row.id, memory_row.source_app_id, job.app_id,
      memory_row.category, job.source_message_id, job.id, memory_row.grant_version
    ) on conflict (entry_id, target_app_id, turn_id) do nothing;
  end loop;

  select * into packet from atum.specialist_handoff_packets candidate
  where candidate.user_id = job.user_id
    and candidate.target_app_id = job.app_id
    and candidate.conversation_id = job.conversation_id
    and candidate.status = 'pending'
    and (candidate.expires_at is null or candidate.expires_at > now())
    and (candidate.claimed_turn_id is null or candidate.claimed_turn_id = job.source_message_id)
  order by candidate.created_at
  limit 1
  for update skip locked;

  if packet.id is not null then
    update atum.specialist_handoff_packets
    set claimed_turn_id = job.source_message_id
    where id = packet.id;
    select * into introduction from atum.introductions where id = packet.introduction_id;
    handoff := jsonb_build_object(
      'introduction_id', introduction.id,
      'from_specialist', introduction.from_specialist,
      'reason', introduction.reason,
      'context_summary', packet.preamble
    );
  end if;

  update atum.specialist_turn_jobs current_job
  set context_snapshot = jsonb_build_object(
    'memory', memory_snapshot,
    'handoff_packet_id', case when packet.id is null then null else to_jsonb(packet.id) end
  ), updated_at = now()
  where current_job.id = job.id;

  return jsonb_build_object(
    'shared_memory', memory_entries,
    'handoff', handoff,
    'memory_truncated', was_truncated
  );
end;
$$;

create function atum.decide_introduction(
  target_introduction_id uuid,
  target_user_id uuid,
  target_decision text,
  share_memory boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  introduction atum.introductions%rowtype;
  target_app atum.apps%rowtype;
  conversation_id uuid;
  category_value atum.memory_category;
  memory_snapshot jsonb := '[]'::jsonb;
begin
  select * into introduction from atum.introductions candidate
  where candidate.id = target_introduction_id and candidate.user_id = target_user_id
  for update;
  if introduction.id is null then return null; end if;
  if target_decision not in ('accepted', 'declined') then
    raise exception 'invalid_introduction_decision' using errcode = '22023';
  end if;
  if introduction.status <> 'offered' then
    return jsonb_build_object(
      'introduction_id', introduction.id,
      'status', introduction.status,
      'conversation_id', introduction.target_conversation_id
    );
  end if;

  if target_decision = 'declined' then
    update atum.introductions set status = 'declined', declined_at = now(),
      memory_opt_in = false, memory_consent_at = now()
    where id = introduction.id;
    if introduction.offer_message_id is not null then
      update atum.messages message set metadata = jsonb_set(
        message.metadata, '{introduction,status}', '"declined"'::jsonb, true
      ) where message.id = introduction.offer_message_id;
    end if;
    return jsonb_build_object('introduction_id', introduction.id, 'status', 'declined', 'conversation_id', null);
  end if;

  select * into target_app from atum.apps app where app.id = introduction.to_app_id and app.status = 'active';
  if target_app.id is null then raise exception 'introduction_target_unavailable' using errcode = '22023'; end if;
  conversation_id := atum.ensure_specialist_conversation(target_user_id, target_app.slug, target_app.display_name);

  if share_memory then
    foreach category_value in array introduction.requested_categories loop
      perform atum.set_app_memory_grant(
        target_user_id,
        target_app.slug,
        category_value::text,
        case when exists (
          select 1 from atum.app_memory_grants existing_grant
          where existing_grant.user_id = target_user_id
            and existing_grant.app_id = target_app.id
            and existing_grant.category = category_value
            and existing_grant.revoked_at is null
            and existing_grant.sensitivity_ceiling = 'sensitive'
        ) then 'sensitive' else 'normal' end
      );
    end loop;
    select coalesce(jsonb_agg(jsonb_build_object(
      'entry_id', memory.id,
      'category', memory.category,
      'grant_version', grant_entry.grant_version
    ) order by memory.created_at desc), '[]'::jsonb)
    into memory_snapshot
    from (
      select * from atum.memory_entries candidate
      where candidate.user_id = target_user_id and candidate.source_app_id <> target_app.id
      order by candidate.created_at desc limit 50
    ) memory
    join atum.app_memory_grants grant_entry
      on grant_entry.user_id = memory.user_id
      and grant_entry.app_id = target_app.id
      and grant_entry.category = memory.category
      and grant_entry.revoked_at is null
      and (memory.sensitivity = 'normal' or grant_entry.sensitivity_ceiling = 'sensitive');
  end if;

  update atum.introductions set status = 'accepted', accepted_at = now(),
    target_conversation_id = conversation_id,
    memory_opt_in = share_memory, memory_consent_at = now()
  where id = introduction.id;
  insert into atum.specialist_handoff_packets (
    introduction_id, user_id, target_app_id, conversation_id, preamble,
    memory_opt_in, memory_snapshot
  ) values (
    introduction.id, target_user_id, target_app.id, conversation_id,
    introduction.context_summary, share_memory, memory_snapshot
  ) on conflict (introduction_id) do nothing;
  if introduction.offer_message_id is not null then
    update atum.messages message set metadata = jsonb_set(
      message.metadata, '{introduction,status}', '"accepted"'::jsonb, true
    ) where message.id = introduction.offer_message_id;
  end if;
  return jsonb_build_object(
    'introduction_id', introduction.id,
    'status', 'accepted',
    'conversation_id', conversation_id
  );
end;
$$;

-- Replace the Phase 3 four-argument finalizer. Introduction creation, reply
-- persistence, packet consumption, and funnel advancement share one fence.
drop function atum.persist_specialist_turn_reply(uuid, uuid, uuid, text);
create function atum.persist_specialist_turn_reply(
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
    for memory_item in select value from jsonb_array_elements(coalesce(job.context_snapshot -> 'memory', '[]'::jsonb)) loop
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
        from jsonb_array_elements_text(coalesce(introduction_offer -> 'requested_categories', '[]'::jsonb)) value
      ), '{}'::atum.memory_category[])
    ) on conflict (source_turn_id, to_app_id) where source_turn_id is not null do nothing
    returning id into introduction_id;
    if introduction_id is null then
      select id into introduction_id from atum.introductions
      where source_turn_id = job.source_message_id and to_app_id = target_app.id;
    end if;
  end if;

  reply_metadata := jsonb_build_object('turn_id', job.source_message_id, 'dispatch_job_id', job.id);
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
    update atum.introductions set offer_message_id = canonical_reply_id where id = introduction_id;
  end if;
  if packet_id is not null then
    update atum.specialist_handoff_packets
    set status = 'consumed', consumed_at = now(), consumed_turn_id = job.source_message_id
    where id = packet_id and status = 'pending' and claimed_turn_id = job.source_message_id;
    update atum.introductions introduction set first_turn_at = coalesce(introduction.first_turn_at, now())
    where introduction.id = (
      select packet.introduction_id from atum.specialist_handoff_packets packet where packet.id = packet_id
    );
  end if;
  update atum.specialist_turn_jobs current_job
  set status = 'completed', lease_token = null, lease_expires_at = null,
      completed_at = now(), updated_at = now(), last_error_code = null
  where current_job.id = job.id;
  update atum.messages source_message set metadata = jsonb_set(
    source_message.metadata,
    '{specialist_dispatch}',
    (source_message.metadata -> 'specialist_dispatch') || jsonb_build_object('state', 'completed'),
    true
  ) where source_message.id = job.source_message_id;
  return jsonb_build_object('state', 'completed', 'reply_id', canonical_reply_id, 'introduction_id', introduction_id);
end;
$$;

create function atum.release_failed_handoff_claim()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.status = 'failed' and old.status = 'processing' then
    update atum.specialist_handoff_packets
    set claimed_turn_id = null
    where claimed_turn_id = new.source_message_id and status = 'pending';
  end if;
  return new;
end;
$$;

create trigger specialist_turn_jobs_release_failed_handoff
  after update of status on atum.specialist_turn_jobs
  for each row execute function atum.release_failed_handoff_claim();

revoke all on function atum.set_app_memory_grant(uuid, text, text, text) from public, anon, authenticated;
revoke all on function atum.load_specialist_turn_context(uuid, uuid) from public, anon, authenticated;
revoke all on function atum.decide_introduction(uuid, uuid, text, boolean) from public, anon, authenticated;
revoke all on function atum.persist_specialist_turn_reply(uuid, uuid, uuid, text, jsonb) from public, anon, authenticated;
revoke all on function atum.release_failed_handoff_claim() from public, anon, authenticated;
grant execute on function atum.set_app_memory_grant(uuid, text, text, text) to service_role;
grant execute on function atum.load_specialist_turn_context(uuid, uuid) to service_role;
grant execute on function atum.decide_introduction(uuid, uuid, text, boolean) to service_role;
grant execute on function atum.persist_specialist_turn_reply(uuid, uuid, uuid, text, jsonb) to service_role;
