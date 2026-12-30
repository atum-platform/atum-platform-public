-- Forward-only Gate 6 repair: preserve a truthful non-owner origin even when
-- a live registry display name contains scalars forbidden by the frozen v9
-- approval surface. Migration 0044 is already applied and remains immutable.

create function atum.safe_memory_origin_display_name(
  candidate text,
  fallback_slug text
)
returns text
language plpgsql
immutable
strict
set search_path = ''
as $$
declare
  scalar_index integer;
  scalar_value integer;
  scalar_text text;
  safe_name text := '';
begin
  for scalar_index in 1..char_length(candidate) loop
    scalar_text := substring(candidate from scalar_index for 1);
    scalar_value := ascii(scalar_text);
    if scalar_value between 0 and 31
      or scalar_value between 127 and 159
      or scalar_value in (173, 1564, 1757, 1807, 6158, 8203, 8204, 8205, 8206, 8207, 8288, 65279, 69821, 69837, 917505)
      or scalar_value between 1536 and 1541
      or scalar_value between 2192 and 2193
      or scalar_value = 2274
      or scalar_value between 8234 and 8238
      or scalar_value between 8289 and 8292
      or scalar_value between 8294 and 8303
      or scalar_value between 65529 and 65531
      or scalar_value between 78896 and 78911
      or scalar_value between 113824 and 113827
      or scalar_value between 119155 and 119162
      or scalar_value between 917536 and 917631
    then
      continue;
    end if;
    safe_name := safe_name || scalar_text;
    exit when char_length(safe_name) = 80;
  end loop;

  if btrim(safe_name) = '' then
    return fallback_slug;
  end if;
  return safe_name;
end;
$$;

revoke all on function atum.safe_memory_origin_display_name(text, text)
  from public, anon, authenticated;

-- Gate 6: forward replacement of the already-applied 0044 memory projection.
-- The provider shape, selection authority, disclosure ledger, function
-- signature, and existing ACL remain unchanged.

create or replace function atum.load_specialist_turn_context(
  target_job_id uuid,
  target_lease_token uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  job atum.specialist_turn_jobs%rowtype;
  memory_row record;
  packet atum.specialist_handoff_packets%rowtype;
  introduction atum.introductions%rowtype;
  memory_entries jsonb := '[]'::jsonb;
  memory_origins jsonb := '[]'::jsonb;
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
           memory.source_date, memory.created_at as recorded_at,
           atum.safe_memory_origin_display_name(source_app.display_name, source_app.slug) as source_app_name,
           grant_entry.grant_version
    from atum.memory_entries memory
    join atum.apps source_app on source_app.id = memory.source_app_id
    join atum.app_memory_grants grant_entry
      on grant_entry.user_id = memory.user_id
      and grant_entry.app_id = job.app_id
      and grant_entry.category = memory.category
      and grant_entry.revoked_at is null
      and (grant_entry.expires_at is null or grant_entry.expires_at > now())
      and atum.identity_pin_is_live(
        grant_entry.installation_id, grant_entry.subject_id, grant_entry.app_id
      )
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
    memory_origins := memory_origins || jsonb_build_array(jsonb_build_object(
      'entry_id', memory_row.id,
      'source_app_id', memory_row.source_app_id,
      'source_app_name', memory_row.source_app_name,
      'recorded_at', memory_row.recorded_at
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
    and candidate.revoked_at is null
    and (candidate.expires_at is null or candidate.expires_at > now())
    and atum.identity_pin_is_live(
      candidate.target_installation_id, candidate.target_subject_id, candidate.target_app_id
    )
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
    'memory_origins', memory_origins,
    'handoff', handoff,
    'memory_truncated', was_truncated
  );
end;
$$;
