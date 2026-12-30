-- W5A-VOICE-WIDGETS Platform P2 Checkpoint 1: Voice Capture v1 DA authority.
--
-- Owns server-authoritative voice-capture state, media-boundary grants (with
-- KMS-sealed key material purged on terminal/revocation/expiry), per-owner
-- monotonic status revisions, immutable command decisions (10 s hands-free
-- cancellation window racing dispatch atomically), spoken agent aliases,
-- capture-scoped Jev digest verification, and global-pool worker + command
-- source DA RPCs for P2 Gateway and P5 Shell routes.
--
-- Security & Client-Trust Invariants (AGENTS.md §3):
--   * All tables live in `atum_private` with RLS enabled and zero direct
--     privileges for `public`, `anon`, `authenticated`, `service_role`,
--     `ledger_service`, or `atum_drive_ingress`.
--   * Every server-owned column (`owner`, `state`, `status_revision`,
--     `posting_device_id`, `device_bound`, `sealed_key_material`, `revoked_at`,
--     `purged_at`, `decided_at`, `occurrence_at_ms`, `definition_digest`,
--     `schedule_id`, `intake_fingerprint`) is mutated exclusively inside
--     `SECURITY DEFINER` RPCs with `search_path = pg_catalog, pg_temp`.
--   * Plaintext attachment keys/IVs are rejected on intake JSON payloads; only
--     opaque KMS-sealed key envelopes are stored and are purged (`NULL`) on
--     revocation, terminal completion/failure, or 7-day expiry.
--   * All public `atum.capture_*` RPCs revoke `PUBLIC`/`anon`/`authenticated`/
--     `ledger_service`/`atum_drive_ingress` and grant `EXECUTE` strictly to
--     `service_role`.
begin;
set local lock_timeout = '5s';

-- ── 1. Tables ────────────────────────────────────────────────────────────────

create table atum_private.capture_rooms (
  owner uuid primary key references atum.principals(id) on delete restrict,
  room_id text not null check (room_id ~ '^![!-~]+$' and length(room_id) <= 1024),
  registered_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp()
);
alter table atum_private.capture_rooms enable row level security;
revoke all on atum_private.capture_rooms
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

create table atum_private.capture_revision_counters (
  owner uuid primary key references atum.principals(id) on delete restrict,
  last_revision bigint not null default 0 check (last_revision between 0 and 9007199254740991)
);
alter table atum_private.capture_revision_counters enable row level security;
revoke all on atum_private.capture_revision_counters
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

create table atum_private.capture_jobs (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals(id) on delete restrict,
  capture_id uuid not null check (
    capture_id::text ~ '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
  ),
  room_id text not null check (room_id ~ '^![!-~]+$' and length(room_id) <= 1024),
  event_id text not null check (event_id ~ '^\$[!-~]+$' and length(event_id) <= 1024),
  start_device_id text not null check (start_device_id ~ '^[^\s\x00-\x1f\x7f]{1,255}$'),
  posting_device_id text not null check (posting_device_id ~ '^[^\s\x00-\x1f\x7f]{1,255}$'),
  device_bound boolean not null,
  duration_ms integer not null check (duration_ms between 500 and 600000),
  recorded_at timestamptz not null,
  tz text not null check (tz ~ '^[A-Za-z][A-Za-z0-9_+-]*(?:/[A-Za-z0-9_+-]+)*$' and length(tz) <= 255),
  source text not null check (source in ('action_button', 'control', 'shortcut', 'in_app')),
  locale text not null check (locale ~ '^[A-Za-z]{2,8}(?:-[A-Za-z0-9]{1,8})*$' and length(locale) <= 64),
  routing_consent integer not null check (routing_consent = 1),
  intake_fingerprint text not null check (intake_fingerprint ~ '^[a-f0-9]{64}$'),
  state text not null check (state in (
    'received', 'transcribing', 'routing', 'needs_confirmation',
    'delivering', 'command', 'done', 'failed'
  )),
  status_revision bigint not null check (status_revision between 1 and 9007199254740991),
  worker_controller uuid references atum_private.cloud_controllers(id) on delete restrict,
  worker_executor uuid,
  lease_token_digest text check (lease_token_digest is null or lease_token_digest ~ '^[a-f0-9]{64}$'),
  lease_expires_at timestamptz,
  attempt_count integer not null default 0 check (attempt_count between 0 and 10),
  transcript text,
  transcript_sha256 text check (transcript_sha256 is null or transcript_sha256 ~ '^[a-f0-9]{64}$'),
  transcript_language text,
  transcript_duration_s double precision check (
    transcript_duration_s is null or (transcript_duration_s >= 0 and transcript_duration_s <= 600)
  ),
  transcript_segments jsonb check (
    transcript_segments is null or jsonb_typeof(transcript_segments) = 'array'
  ),
  transcript_model text,
  transcribed_at timestamptz,
  candidate_agent_user_ids jsonb check (
    candidate_agent_user_ids is null or (
      jsonb_typeof(candidate_agent_user_ids) = 'array'
      and jsonb_array_length(candidate_agent_user_ids) between 1 and 5
    )
  ),
  confirmation_expires_at timestamptz,
  delivery_route text check (
    delivery_route is null or delivery_route in ('inbox', 'drive', 'inbox_untranscribed')
  ),
  delivery_receipt_code text check (
    delivery_receipt_code is null or delivery_receipt_code in ('R1', 'R1b', 'R1c', 'R2', 'R4', 'R5', 'R9')
  ),
  delivery_agent_user_id text check (
    delivery_agent_user_id is null or length(delivery_agent_user_id) <= 255
  ),
  delivery_title text,
  delivery_path text,
  delivery_attempts integer not null default 0 check (delivery_attempts >= 0),
  delivery_next_attempt_at timestamptz,
  delivery_deadline_at timestamptz,
  receipt jsonb,
  offer_agent_user_id text check (
    offer_agent_user_id is null or length(offer_agent_user_id) <= 255
  ),
  offer_expires_at timestamptz,
  failure_reason text check (
    failure_reason is null or failure_reason in ('revoked', 'drive', 'aborted', 'media_mismatch')
  ),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  terminal_at timestamptz,
  unique (owner, capture_id),
  unique (owner, status_revision),
  check ((state = 'failed') = (failure_reason is not null)),
  check (state <> 'done' or receipt is not null),
  check (
    state <> 'needs_confirmation'
    or (
      transcript is not null
      and length(transcript) > 0
      and transcript_sha256 is not null
      and candidate_agent_user_ids is not null
      and confirmation_expires_at is not null
    )
  ),
  check ((lease_token_digest is null) = (lease_expires_at is null)),
  check ((offer_agent_user_id is null) = (offer_expires_at is null))
);
create index capture_jobs_pool_claim_idx
  on atum_private.capture_jobs (created_at, id)
  where state in ('received', 'transcribing');
create index capture_jobs_delivering_idx
  on atum_private.capture_jobs (delivery_next_attempt_at, id)
  where state = 'delivering';
create index capture_jobs_confirm_exp_idx
  on atum_private.capture_jobs (confirmation_expires_at)
  where state = 'needs_confirmation';
alter table atum_private.capture_jobs enable row level security;
revoke all on atum_private.capture_jobs
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

create table atum_private.capture_grants (
  job_id uuid primary key references atum_private.capture_jobs(id) on delete cascade,
  owner uuid not null references atum.principals(id) on delete restrict,
  capture_id uuid not null,
  room_id text not null check (room_id ~ '^![!-~]+$' and length(room_id) <= 1024),
  event_id text not null check (event_id ~ '^\$[!-~]+$' and length(event_id) <= 1024),
  verified_device_id text not null check (verified_device_id ~ '^[^\s\x00-\x1f\x7f]{1,255}$'),
  mxc text not null check (
    mxc ~ '^mxc://(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(?::[0-9]{1,5})?/[A-Za-z0-9_-]+$'
    and length(mxc) <= 1024
  ),
  sha256 text not null check (sha256 ~ '^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]$'),
  bytes integer not null check (bytes between 1 and 16777216),
  sealed_key_material text check (
    sealed_key_material is null or octet_length(sealed_key_material) between 1 and 8192
  ),
  issued_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  revoked_at timestamptz,
  purged_at timestamptz,
  unique (owner, capture_id),
  check (expires_at > issued_at and expires_at <= issued_at + interval '7 days'),
  check (revoked_at is null or sealed_key_material is null),
  check (purged_at is null or sealed_key_material is null)
);
create index capture_grants_purge_idx
  on atum_private.capture_grants (expires_at)
  where sealed_key_material is not null;
alter table atum_private.capture_grants enable row level security;
revoke all on atum_private.capture_grants
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

create table atum_private.capture_commands (
  owner uuid not null references atum.principals(id) on delete restrict,
  capture_id uuid not null,
  job_id uuid not null unique references atum_private.capture_jobs(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  agent_user_id text not null check (
    agent_user_id ~ '^@[^\s:\x00-\x1f\x7f]+:(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(?::[0-9]{1,5})?$'
    and length(agent_user_id) <= 255
  ),
  transcript_sha256 text not null check (transcript_sha256 ~ '^[a-f0-9]{64}$'),
  source text not null check (source in ('hands_free', 'confirmed', 'offer')),
  decided_at timestamptz not null,
  schedule_id text not null check (
    schedule_id ~ '^capture-[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
  ),
  occurrence_at_ms bigint not null check (occurrence_at_ms between 0 and 9007199254740991),
  definition_digest text not null check (definition_digest ~ '^[a-f0-9]{64}$'),
  room text not null check (room ~ '^![!-~]+$' and length(room) <= 1024),
  notice_event text check (
    notice_event is null or (notice_event ~ '^\$[!-~]+$' and length(notice_event) <= 1024)
  ),
  notice_at timestamptz,
  dispatch_after timestamptz,
  state text not null default 'queued' check (state in ('queued', 'cancelled', 'dispatching')),
  occurrence_id uuid references atum_private.cloud_occurrences(id) on delete set null,
  stop_requested_at timestamptz,
  dispatched_at timestamptz,
  cancelled_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  primary key (owner, capture_id),
  check (schedule_id = 'capture-' || capture_id::text),
  check ((notice_event is null) = (notice_at is null)),
  check (
    source = 'hands_free'
    or (notice_event is null and notice_at is null and dispatch_after = decided_at)
  ),
  check (
    source <> 'hands_free'
    or (
      (notice_at is null and dispatch_after is null)
      or (notice_at is not null and notice_at >= decided_at and dispatch_after = notice_at + interval '10 seconds')
    )
  )
);
create index capture_commands_agent_ready_idx
  on atum_private.capture_commands (agent, decided_at)
  where state = 'queued' or (state = 'dispatching' and occurrence_id is null and stop_requested_at is null);
create index capture_commands_occ_idx
  on atum_private.capture_commands (agent, schedule_id, occurrence_at_ms);
alter table atum_private.capture_commands enable row level security;
revoke all on atum_private.capture_commands
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

create table atum_private.capture_agent_aliases (
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  position smallint not null check (position between 1 and 3),
  alias text not null check (
    char_length(btrim(alias)) between 1 and 80
    and alias !~ '[\x00-\x1f\x7f]'
  ),
  normalized_alias text not null check (char_length(normalized_alias) between 2 and 40),
  updated_at timestamptz not null default clock_timestamp(),
  primary key (owner, agent, position),
  unique (owner, normalized_alias)
);
create index capture_agent_aliases_owner_agent_idx
  on atum_private.capture_agent_aliases (owner, agent);
alter table atum_private.capture_agent_aliases enable row level security;
revoke all on atum_private.capture_agent_aliases
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- ── 2. Private helpers & immutability / occurrence sync triggers ─────────────

create function atum_private.capture_iso_utc(p_ts timestamptz) returns text
language sql immutable strict set search_path = pg_catalog, pg_temp as $$
  select case
    when floor(extract(milliseconds from p_ts))::int % 1000 = 0 then
      to_char(p_ts at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
    else
      to_char(p_ts at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
  end
$$;

create function atum_private.capture_hex_hash(p_text text) returns text
language sql immutable strict security definer set search_path = pg_catalog, pg_temp as $$
  select encode(extensions.digest(convert_to(p_text, 'utf8'), 'sha256'), 'hex')
$$;

create function atum_private.capture_command_def_hash(
  p_capture_id uuid,
  p_agent_principal uuid,
  p_transcript_hash text
) returns text
language sql immutable strict security definer set search_path = pg_catalog, pg_temp as $$
  select encode(
    extensions.digest(
      convert_to('atum.capture-command/1', 'utf8')
        || '\x00'::bytea || convert_to(lower(p_capture_id::text), 'utf8')
        || '\x00'::bytea || convert_to(lower(p_agent_principal::text), 'utf8')
        || '\x00'::bytea || convert_to(p_transcript_hash, 'utf8'),
      'sha256'
    ),
    'hex'
  )
$$;

create function atum_private.capture_normalize_name(p_raw text) returns text
language sql immutable strict set search_path = pg_catalog, pg_temp as $$
  select btrim(
    regexp_replace(
      regexp_replace(
        replace(lower(normalize(p_raw, NFD)), 'đ', 'd'),
        '[\u0300-\u036f\u1ab0-\u1aff\u1dc0-\u1dff\u20d0-\u20ff\ufe20-\ufe2f]',
        '',
        'g'
      ),
      '\s+',
      ' ',
      'g'
    )
  )
$$;

create function atum_private.capture_is_filing_phrase(p_normalized text) returns boolean
language sql immutable strict set search_path = pg_catalog, pg_temp as $$
  select p_normalized in (
    'drive',
    'save to drive',
    'save this to drive',
    'luu drive',
    'luu vao drive',
    'luu len drive'
  )
$$;

create function atum_private.capture_next_revision(p_owner uuid) returns bigint
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_rev bigint;
begin
  insert into atum_private.capture_revision_counters (owner, last_revision)
  values (p_owner, 1)
  on conflict (owner) do update
    set last_revision = atum_private.capture_revision_counters.last_revision + 1
  returning last_revision into v_rev;
  return v_rev;
end $$;

create function atum_private.capture_guard_command_immutability() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if new.owner is distinct from old.owner
     or new.capture_id is distinct from old.capture_id
     or new.job_id is distinct from old.job_id
     or new.agent is distinct from old.agent
     or new.agent_user_id is distinct from old.agent_user_id
     or new.transcript_sha256 is distinct from old.transcript_sha256
     or new.source is distinct from old.source
     or new.decided_at is distinct from old.decided_at
     or new.schedule_id is distinct from old.schedule_id
     or new.occurrence_at_ms is distinct from old.occurrence_at_ms
     or new.definition_digest is distinct from old.definition_digest
     or new.room is distinct from old.room then
    raise exception 'capture_command_immutable' using errcode = '22023';
  end if;
  if old.notice_event is not null and (
    new.notice_event is distinct from old.notice_event
    or new.notice_at is distinct from old.notice_at
    or new.dispatch_after is distinct from old.dispatch_after
  ) then
    raise exception 'capture_command_notice_immutable' using errcode = '22023';
  end if;
  if old.occurrence_id is not null
     and new.occurrence_id is distinct from old.occurrence_id
     and (
       new.occurrence_id is not null
       or exists (select 1 from atum_private.cloud_occurrences where id = old.occurrence_id)
     ) then
    raise exception 'capture_command_immutable' using errcode = '22023';
  end if;
  if old.state in ('cancelled', 'dispatching') and new.state is distinct from old.state then
    raise exception 'capture_command_state_terminal' using errcode = '22023';
  end if;
  return new;
end $$;

create trigger capture_commands_immutability_guard
  before update on atum_private.capture_commands
  for each row execute function atum_private.capture_guard_command_immutability();

create function atum_private.capture_grant_json(g atum_private.capture_grants) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object(
    'owner', g.owner,
    'verifiedDeviceId', g.verified_device_id,
    'captureId', g.capture_id,
    'roomId', g.room_id,
    'eventId', g.event_id,
    'mxc', g.mxc,
    'sha256', g.sha256,
    'bytes', g.bytes,
    'issuedAt', atum_private.capture_iso_utc(g.issued_at),
    'expiresAt', atum_private.capture_iso_utc(g.expires_at)
  )
$$;

create function atum_private.capture_command_decision_json(c atum_private.capture_commands) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object(
    'scheduleId', c.schedule_id,
    'occurrenceAt', c.occurrence_at_ms,
    'roomId', c.room,
    'definitionDigest', c.definition_digest,
    'agentPrincipal', c.agent,
    'owner', c.owner,
    'captureId', c.capture_id,
    'transcriptSha256', c.transcript_sha256,
    'source', c.source,
    'decidedAt', atum_private.capture_iso_utc(c.decided_at),
    'noticeEvent', c.notice_event,
    'noticeAt', case when c.notice_at is not null then atum_private.capture_iso_utc(c.notice_at) else null end,
    'dispatchAfter', case when c.dispatch_after is not null then atum_private.capture_iso_utc(c.dispatch_after) else null end
  )
$$;

create function atum_private.capture_command_outcome_json(c atum_private.capture_commands) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  o atum_private.cloud_occurrences;
  v_dispatch_after text := case when c.dispatch_after is not null
    then atum_private.capture_iso_utc(c.dispatch_after) else null end;
  v_base jsonb := jsonb_build_object(
    'agentUserId', c.agent_user_id,
    'dispatchAfter', v_dispatch_after
  );
begin
  if c.state = 'queued' then
    return v_base || jsonb_build_object('state', 'queued');
  end if;
  if c.state = 'cancelled' then
    return v_base || jsonb_build_object('state', 'cancelled');
  end if;

  select * into o
  from atum_private.cloud_occurrences
  where (c.occurrence_id is not null and id = c.occurrence_id)
     or (agent = c.agent and schedule_id = c.schedule_id and occurrence_at_ms = c.occurrence_at_ms)
  limit 1;

  if not found then
    -- Dispatch reserved in capture_commands but no occurrence claimed yet:
    -- report stopped if stop was requested, otherwise keep queued until claim.
    if c.stop_requested_at is not null then
      return v_base || jsonb_build_object('state', 'stopped');
    end if;
    return v_base || jsonb_build_object('state', 'queued');
  end if;

  if o.state in ('claimed', 'dispatched') then
    return v_base || jsonb_build_object('state', 'dispatched');
  end if;

  if o.state = 'completed' then
    if o.outcome = 'answered' and o.published_event is not null then
      return v_base || jsonb_build_object(
        'state', 'reply_published',
        'roomId', o.room,
        'eventId', o.published_event
      );
    elsif o.outcome = 'answered' then
      return v_base || jsonb_build_object('state', 'completed');
    elsif o.outcome = 'stopped' then
      return v_base || jsonb_build_object('state', 'stopped');
    elsif o.outcome = 'uncertain' then
      return v_base || jsonb_build_object('state', 'uncertain', 'reason', 'may_have_acted');
    else
      return v_base || jsonb_build_object('state', 'failed');
    end if;
  end if;

  if o.state = 'skipped' and o.skip_reason = 'stopped' then
    return v_base || jsonb_build_object('state', 'stopped');
  end if;

  return v_base || jsonb_build_object('state', 'failed');
end $$;

create function atum_private.capture_job_json(j atum_private.capture_jobs) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_base jsonb := jsonb_build_object(
    'jobId', j.id,
    'captureId', j.capture_id,
    'roomId', j.room_id,
    'eventId', j.event_id,
    'postingDeviceId', j.posting_device_id,
    'deviceBound', j.device_bound,
    'statusRevision', j.status_revision,
    'state', j.state
  );
  c atum_private.capture_commands;
begin
  if j.state in ('received', 'transcribing', 'routing', 'delivering') then
    return v_base;
  end if;
  if j.state = 'needs_confirmation' then
    return v_base || jsonb_build_object(
      'transcript', j.transcript,
      'transcriptSha256', j.transcript_sha256,
      'candidateAgentUserIds', j.candidate_agent_user_ids,
      'expiresAt', atum_private.capture_iso_utc(j.confirmation_expires_at)
    );
  end if;
  if j.state = 'done' then
    if j.receipt->>'code' in ('R1b', 'R1c') and j.transcript_sha256 is not null then
      return v_base || jsonb_build_object(
        'receipt', j.receipt,
        'transcriptSha256', j.transcript_sha256
      );
    end if;
    return v_base || jsonb_build_object('receipt', j.receipt);
  end if;
  if j.state = 'failed' then
    return v_base || jsonb_build_object('reason', j.failure_reason);
  end if;
  if j.state = 'command' then
    select * into c from atum_private.capture_commands
    where owner = j.owner and capture_id = j.capture_id;
    return v_base || jsonb_build_object('command', atum_private.capture_command_outcome_json(c));
  end if;
  return v_base;
end $$;

create function atum_private.capture_purge_grant_key(p_job_id uuid, p_now timestamptz) returns void
language sql security definer set search_path = pg_catalog, pg_temp as $$
  update atum_private.capture_grants
  set sealed_key_material = null,
      purged_at = coalesce(purged_at, p_now)
  where job_id = p_job_id
    and sealed_key_material is not null
$$;

create function atum_private.capture_create_command_row(
  p_job atum_private.capture_jobs,
  p_agent uuid,
  p_agent_user_id text,
  p_room text,
  p_source text
) returns atum_private.capture_commands
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_decided timestamptz := date_trunc('milliseconds', clock_timestamp());
  v_occ_ms bigint := round(extract(epoch from v_decided) * 1000)::bigint;
  v_def text := atum_private.capture_command_def_hash(p_job.capture_id, p_agent, p_job.transcript_sha256);
  v_cmd atum_private.capture_commands;
begin
  insert into atum_private.capture_commands (
    owner, capture_id, job_id, agent, agent_user_id, transcript_sha256,
    source, decided_at, schedule_id, occurrence_at_ms, definition_digest,
    room, notice_event, notice_at, dispatch_after, state, created_at, updated_at
  ) values (
    p_job.owner,
    p_job.capture_id,
    p_job.id,
    p_agent,
    p_agent_user_id,
    p_job.transcript_sha256,
    p_source,
    v_decided,
    'capture-' || p_job.capture_id::text,
    v_occ_ms,
    v_def,
    p_room,
    null,
    null,
    case when p_source = 'hands_free' then null else v_decided end,
    'queued',
    v_decided,
    v_decided
  )
  on conflict (owner, capture_id) do nothing;

  select * into strict v_cmd
  from atum_private.capture_commands
  where owner = p_job.owner and capture_id = p_job.capture_id;
  return v_cmd;
end $$;

-- Sync capture command occurrence link, job status_revision, terminal key purge
-- (both completed and skipped occurrences), and late pre-claim stops whenever a
-- capture-prefixed cloud occurrence advances.
create function atum_private.capture_sync_occurrence_trigger() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  c atum_private.capture_commands;
  v_now timestamptz := clock_timestamp();
  v_rev bigint;
  v_terminal boolean;
begin
  select * into c
  from atum_private.capture_commands
  where agent = new.agent
    and schedule_id = new.schedule_id
    and occurrence_at_ms = new.occurrence_at_ms;
  if not found then
    return new;
  end if;

  if c.occurrence_id is null then
    update atum_private.capture_commands
    set occurrence_id = new.id,
        updated_at = v_now
    where owner = c.owner
      and capture_id = c.capture_id
      and occurrence_id is null;
  end if;

  if tg_op = 'INSERT' and c.stop_requested_at is not null then
    insert into atum_private.cloud_turn_stops (owner, agent, room, event)
    values (c.owner, new.agent, new.room, '$atum-occurrence-' || new.id::text)
    on conflict do nothing;
  end if;

  if tg_op = 'INSERT'
     or new.state is distinct from old.state
     or new.outcome is distinct from old.outcome
     or new.published_event is distinct from old.published_event
     or new.skip_reason is distinct from old.skip_reason then
    v_terminal := (new.state in ('completed', 'skipped'));
    v_rev := atum_private.capture_next_revision(c.owner);
    update atum_private.capture_jobs
    set status_revision = v_rev,
        terminal_at = case when v_terminal then coalesce(terminal_at, v_now) else terminal_at end,
        updated_at = v_now
    where id = c.job_id and state = 'command';

    if v_terminal then
      perform atum_private.capture_purge_grant_key(c.job_id, v_now);
    end if;
  end if;

  return new;
end $$;

create trigger capture_occurrence_sync_after
  after insert or update on atum_private.cloud_occurrences
  for each row
  when (new.schedule_id like 'capture-%')
  execute function atum_private.capture_sync_occurrence_trigger();

-- Account deletion erasure helper (wired into account_deletion_erase_principal below).
create function atum_private.capture_erase_principal(p_principal uuid) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  delete from atum_private.capture_grants where owner = p_principal;
  delete from atum_private.capture_commands where owner = p_principal or agent = p_principal;
  delete from atum_private.capture_jobs where owner = p_principal;
  delete from atum_private.capture_agent_aliases where owner = p_principal or agent = p_principal;
  delete from atum_private.capture_rooms where owner = p_principal;
  delete from atum_private.capture_revision_counters where owner = p_principal;
end $$;

-- Register capture erasure into 0573's deployed erasure chain (same pattern as 0612).
do $$
declare
  body text;
  marker text := 'delete from atum_private.guest_contacts where owner=p;';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if length(body) - length(replace(body, marker, '')) <> length(marker) then
    raise exception '0617 account deletion erasure predecessor drift';
  end if;
  execute replace(body, marker, 'perform atum_private.capture_erase_principal(p);' || E'\n ' || marker);
end $$;

revoke all on function
  atum_private.capture_iso_utc(timestamptz),
  atum_private.capture_hex_hash(text),
  atum_private.capture_command_def_hash(uuid, uuid, text),
  atum_private.capture_normalize_name(text),
  atum_private.capture_is_filing_phrase(text),
  atum_private.capture_next_revision(uuid),
  atum_private.capture_guard_command_immutability(),
  atum_private.capture_grant_json(atum_private.capture_grants),
  atum_private.capture_command_decision_json(atum_private.capture_commands),
  atum_private.capture_command_outcome_json(atum_private.capture_commands),
  atum_private.capture_job_json(atum_private.capture_jobs),
  atum_private.capture_purge_grant_key(uuid, timestamptz),
  atum_private.capture_create_command_row(atum_private.capture_jobs, uuid, text, text, text),
  atum_private.capture_sync_occurrence_trigger(),
  atum_private.capture_erase_principal(uuid)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- ── 3. Shell-facing DA RPCs (P5) ─────────────────────────────────────────────

create function atum.capture_register_room(p_owner uuid, p_room_id text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
begin
  if p_owner is null or p_room_id is null or p_room_id !~ '^![!-~]+$' or length(p_room_id) > 1024 then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  if not atum_private.cloud_owner_serial(p_owner) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  insert into atum_private.capture_rooms (owner, room_id, registered_at, updated_at)
  values (p_owner, p_room_id, v_now, v_now)
  on conflict (owner) do update
    set room_id = excluded.room_id,
        updated_at = excluded.updated_at;

  return jsonb_build_object('roomId', p_room_id);
end $$;

create function atum.capture_intake(
  p_owner uuid,
  p_verified_device_id text,
  p_input jsonb,
  p_sealed_key_material text,
  p_intake_fingerprint text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_room atum_private.capture_rooms;
  v_existing atum_private.capture_jobs;
  v_job atum_private.capture_jobs;
  v_capture_id uuid;
  v_room_id text;
  v_event_id text;
  v_start_device_id text;
  v_duration_ms integer;
  v_recorded_at timestamptz;
  v_tz text;
  v_source text;
  v_locale text;
  v_consent integer;
  v_media jsonb;
  v_mxc text;
  v_sha256 text;
  v_bytes integer;
  v_device_bound boolean;
  v_rev bigint;
begin
  if p_owner is null or not atum_private.cloud_owner_serial(p_owner) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  if p_verified_device_id is null or p_verified_device_id !~ '^[^\s\x00-\x1f\x7f]{1,255}$'
     or p_intake_fingerprint is null or p_intake_fingerprint !~ '^[a-f0-9]{64}$'
     or p_sealed_key_material is null or octet_length(p_sealed_key_material) not between 1 and 8192
     or p_input is null or jsonb_typeof(p_input) is distinct from 'object' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  if exists (
    select 1 from jsonb_object_keys(p_input) k
    where k not in (
      'v', 'captureId', 'roomId', 'eventId', 'startDeviceId',
      'media', 'durationMs', 'recordedAt', 'tz', 'source', 'locale', 'routingConsent'
    )
  ) then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  -- Check routingConsent before room/idempotency per §2.3 intake check order.
  if jsonb_typeof(p_input->'routingConsent') is distinct from 'number'
     or coalesce(p_input->>'routingConsent', '') !~ '^-?[0-9]{1,9}$' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  v_consent := (p_input->>'routingConsent')::integer;
  if v_consent <> 1 then
    raise exception 'capture_consent_required' using errcode = 'PT428';
  end if;

  if jsonb_typeof(p_input->'v') is distinct from 'number'
     or coalesce(p_input->>'v', '') <> '1'
     or jsonb_typeof(p_input->'captureId') is distinct from 'string'
     or coalesce(p_input->>'captureId', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
     or jsonb_typeof(p_input->'roomId') is distinct from 'string'
     or coalesce(p_input->>'roomId', '') !~ '^![!-~]+$'
     or length(p_input->>'roomId') > 1024
     or jsonb_typeof(p_input->'eventId') is distinct from 'string'
     or coalesce(p_input->>'eventId', '') !~ '^\$[!-~]+$'
     or length(p_input->>'eventId') > 1024
     or jsonb_typeof(p_input->'startDeviceId') is distinct from 'string'
     or coalesce(p_input->>'startDeviceId', '') !~ '^[^\s\x00-\x1f\x7f]{1,255}$'
     or jsonb_typeof(p_input->'durationMs') is distinct from 'number'
     or coalesce(p_input->>'durationMs', '') !~ '^[0-9]{1,7}$'
     or jsonb_typeof(p_input->'recordedAt') is distinct from 'string'
     or coalesce(p_input->>'recordedAt', '') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?Z$'
     or jsonb_typeof(p_input->'tz') is distinct from 'string'
     or coalesce(p_input->>'tz', '') !~ '^[A-Za-z][A-Za-z0-9_+-]*(?:/[A-Za-z0-9_+-]+)*$'
     or length(p_input->>'tz') > 255
     or jsonb_typeof(p_input->'source') is distinct from 'string'
     or p_input->>'source' not in ('action_button', 'control', 'shortcut', 'in_app')
     or jsonb_typeof(p_input->'locale') is distinct from 'string'
     or coalesce(p_input->>'locale', '') !~ '^[A-Za-z]{2,8}(?:-[A-Za-z0-9]{1,8})*$'
     or length(p_input->>'locale') > 64
     or jsonb_typeof(p_input->'media') is distinct from 'object' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  v_media := p_input->'media';
  -- Plaintext key/iv must never reach PostgreSQL; Shell seals them before calling DA.
  if exists (select 1 from jsonb_object_keys(v_media) k where k not in ('mxc', 'sha256', 'bytes'))
     or jsonb_typeof(v_media->'mxc') is distinct from 'string'
     or coalesce(v_media->>'mxc', '') !~ '^mxc://(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(?::[0-9]{1,5})?/[A-Za-z0-9_-]+$'
     or length(v_media->>'mxc') > 1024
     or jsonb_typeof(v_media->'sha256') is distinct from 'string'
     or coalesce(v_media->>'sha256', '') !~ '^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]$'
     or jsonb_typeof(v_media->'bytes') is distinct from 'number'
     or coalesce(v_media->>'bytes', '') !~ '^[0-9]{1,8}$' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  v_duration_ms := (p_input->>'durationMs')::integer;
  v_bytes := (v_media->>'bytes')::integer;
  if v_duration_ms not between 500 and 600000 or v_bytes not between 1 and 16777216 then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  begin
    v_recorded_at := (p_input->>'recordedAt')::timestamptz;
  exception when invalid_datetime_format or datetime_field_overflow then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end;

  v_capture_id := (p_input->>'captureId')::uuid;
  v_room_id := p_input->>'roomId';
  v_event_id := p_input->>'eventId';
  v_start_device_id := p_input->>'startDeviceId';
  v_tz := p_input->>'tz';
  v_source := p_input->>'source';
  v_locale := p_input->>'locale';
  v_mxc := v_media->>'mxc';
  v_sha256 := v_media->>'sha256';

  -- Step 4: room must match owner's registered Voice capture room.
  select * into v_room from atum_private.capture_rooms where owner = p_owner for share;
  if not found or v_room.room_id <> v_room_id then
    raise exception 'capture_room_mismatch' using errcode = 'PT403';
  end if;

  -- Step 7: idempotency on (owner, captureId).
  select * into v_existing
  from atum_private.capture_jobs
  where owner = p_owner and capture_id = v_capture_id
  for update;

  if found then
    if v_existing.intake_fingerprint = p_intake_fingerprint then
      -- Exact replay returns existing job without minting/restoring any grant or altering postingDeviceId.
      return jsonb_build_object('job', atum_private.capture_job_json(v_existing));
    end if;
    raise exception 'capture_conflict' using errcode = 'PT409';
  end if;

  v_device_bound := (v_start_device_id = p_verified_device_id);
  v_rev := atum_private.capture_next_revision(p_owner);

  insert into atum_private.capture_jobs (
    owner, capture_id, room_id, event_id, start_device_id, posting_device_id,
    device_bound, duration_ms, recorded_at, tz, source, locale, routing_consent,
    intake_fingerprint, state, status_revision, created_at, updated_at
  ) values (
    p_owner, v_capture_id, v_room_id, v_event_id, v_start_device_id, p_verified_device_id,
    v_device_bound, v_duration_ms, v_recorded_at, v_tz, v_source, v_locale, v_consent,
    p_intake_fingerprint, 'received', v_rev, v_now, v_now
  ) returning * into v_job;

  insert into atum_private.capture_grants (
    job_id, owner, capture_id, room_id, event_id, verified_device_id,
    mxc, sha256, bytes, sealed_key_material, issued_at, expires_at
  ) values (
    v_job.id, p_owner, v_capture_id, v_room_id, v_event_id, p_verified_device_id,
    v_mxc, v_sha256, v_bytes, p_sealed_key_material, v_now, v_now + interval '7 days'
  );

  return jsonb_build_object('job', atum_private.capture_job_json(v_job));
end $$;

create function atum.capture_status(p_owner uuid, p_since bigint default 0) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_jobs jsonb;
begin
  if p_owner is null or p_since is null or p_since < 0 or p_since > 9007199254740991 then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select coalesce(jsonb_agg(atum_private.capture_job_json(j) order by j.status_revision asc), '[]'::jsonb)
  into v_jobs
  from (
    select *
    from atum_private.capture_jobs
    where owner = p_owner
      and status_revision > p_since
    order by status_revision asc
    limit 50
  ) j;

  return jsonb_build_object('jobs', v_jobs);
end $$;

create function atum.capture_decide(p_owner uuid, p_capture_id uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_action text;
  v_transcript_hash text;
  v_agent_user_id text;
  v_job atum_private.capture_jobs;
  v_grant atum_private.capture_grants;
  v_cmd atum_private.capture_commands;
  v_agent_principal uuid;
  v_agent_room text;
  v_rev bigint;
begin
  if p_owner is null or not atum_private.cloud_owner_serial(p_owner) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  if p_capture_id is null or p_input is null or jsonb_typeof(p_input) is distinct from 'object' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  v_action := p_input->>'action';
  if v_action not in ('inbox', 'send') then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  if v_action = 'inbox' and exists (
    select 1 from jsonb_object_keys(p_input) k where k not in ('action', 'transcriptSha256')
  ) then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  if v_action = 'send' and exists (
    select 1 from jsonb_object_keys(p_input) k where k not in ('action', 'transcriptSha256', 'agentUserId')
  ) then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  if jsonb_typeof(p_input->'transcriptSha256') is distinct from 'string'
     or coalesce(p_input->>'transcriptSha256', '') !~ '^[a-f0-9]{64}$' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  v_transcript_hash := p_input->>'transcriptSha256';

  if p_input ? 'agentUserId' then
    if jsonb_typeof(p_input->'agentUserId') is distinct from 'string'
       or coalesce(p_input->>'agentUserId', '') !~ '^@[^\s:\x00-\x1f\x7f]+:(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(?::[0-9]{1,5})?$'
       or length(p_input->>'agentUserId') > 255 then
      raise exception 'capture_invalid_request' using errcode = 'PT400';
    end if;
    v_agent_user_id := p_input->>'agentUserId';
  end if;

  select * into v_job
  from atum_private.capture_jobs
  where owner = p_owner and capture_id = p_capture_id
  for update;
  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;

  select * into v_grant
  from atum_private.capture_grants
  where job_id = v_job.id
  for update;

  if v_grant.revoked_at is not null then
    raise exception 'capture_grant_revoked' using errcode = 'PT409';
  end if;

  -- Idempotent replay of an already-accepted confirmed/offer command decision.
  if v_job.state = 'command' and v_action = 'send' then
    select * into v_cmd
    from atum_private.capture_commands
    where owner = p_owner and capture_id = p_capture_id;
    if found and v_cmd.source in ('confirmed', 'offer')
       and v_cmd.transcript_sha256 = v_transcript_hash
       and (v_agent_user_id is null or v_agent_user_id = v_cmd.agent_user_id) then
      return jsonb_build_object('job', atum_private.capture_job_json(v_job));
    end if;
    raise exception 'capture_decision_closed' using errcode = 'PT409';
  end if;

  if v_job.state = 'needs_confirmation' then
    if v_job.confirmation_expires_at <= v_now then
      raise exception 'capture_decision_closed' using errcode = 'PT409';
    end if;
    if v_job.transcript_sha256 is distinct from v_transcript_hash then
      raise exception 'capture_transcript_mismatch' using errcode = 'PT409';
    end if;

    if v_action = 'inbox' then
      v_rev := atum_private.capture_next_revision(p_owner);
      update atum_private.capture_jobs
      set state = 'delivering',
          delivery_route = 'inbox',
          delivery_receipt_code = 'R1',
          delivery_agent_user_id = null,
          delivery_next_attempt_at = v_now,
          delivery_deadline_at = v_now + interval '24 hours',
          candidate_agent_user_ids = null,
          confirmation_expires_at = null,
          status_revision = v_rev,
          updated_at = v_now
      where id = v_job.id
      returning * into v_job;
      return jsonb_build_object('job', atum_private.capture_job_json(v_job));
    end if;

    -- action = 'send' on needs_confirmation
    if v_agent_user_id is null then
      if jsonb_array_length(v_job.candidate_agent_user_ids) <> 1 then
        raise exception 'capture_invalid_request' using errcode = 'PT400';
      end if;
      v_agent_user_id := v_job.candidate_agent_user_ids->>0;
    elsif not exists (
      select 1 from jsonb_array_elements_text(v_job.candidate_agent_user_ids) c
      where c = v_agent_user_id
    ) then
      raise exception 'capture_forbidden' using errcode = 'PT403';
    end if;

    select m.principal, cr.room_id
    into v_agent_principal, v_agent_room
    from atum.matrix_agents m
    join atum.principals ap on ap.id = m.principal and ap.kind = 'agent' and ap.state = 'active'
    left join atum_private.canonical_rooms cr on cr.owner = m.owner and cr.agent = m.principal
    where m.owner = p_owner
      and m.matrix_user = v_agent_user_id
      and m.app_id is null;

    v_rev := atum_private.capture_next_revision(p_owner);
    if v_agent_principal is null or v_agent_room is null then
      update atum_private.capture_jobs
      set state = 'delivering',
          delivery_route = 'inbox',
          delivery_receipt_code = 'R5',
          delivery_agent_user_id = v_agent_user_id,
          delivery_next_attempt_at = v_now,
          delivery_deadline_at = v_now + interval '24 hours',
          candidate_agent_user_ids = null,
          confirmation_expires_at = null,
          status_revision = v_rev,
          updated_at = v_now
      where id = v_job.id
      returning * into v_job;
      return jsonb_build_object('job', atum_private.capture_job_json(v_job));
    end if;

    perform atum_private.capture_create_command_row(
      v_job, v_agent_principal, v_agent_user_id, v_agent_room, 'confirmed'
    );
    update atum_private.capture_jobs
    set state = 'command',
        candidate_agent_user_ids = null,
        confirmation_expires_at = null,
        status_revision = v_rev,
        updated_at = v_now
    where id = v_job.id
    returning * into v_job;

    return jsonb_build_object('job', atum_private.capture_job_json(v_job));
  end if;

  -- Send offer acceptance on R1b / R1c done jobs (keeps Inbox note in place; purged key stays purged).
  if v_job.state = 'done'
     and v_action = 'send'
     and v_job.receipt->>'code' in ('R1b', 'R1c')
     and v_job.offer_agent_user_id is not null then
    if v_job.offer_expires_at is null or v_job.offer_expires_at <= v_now then
      raise exception 'capture_decision_closed' using errcode = 'PT409';
    end if;
    if v_job.transcript_sha256 is distinct from v_transcript_hash then
      raise exception 'capture_transcript_mismatch' using errcode = 'PT409';
    end if;
    if v_agent_user_id is not null and v_agent_user_id <> v_job.offer_agent_user_id then
      raise exception 'capture_forbidden' using errcode = 'PT403';
    end if;
    v_agent_user_id := v_job.offer_agent_user_id;

    select m.principal, cr.room_id
    into v_agent_principal, v_agent_room
    from atum.matrix_agents m
    join atum.principals ap on ap.id = m.principal and ap.kind = 'agent' and ap.state = 'active'
    left join atum_private.canonical_rooms cr on cr.owner = m.owner and cr.agent = m.principal
    where m.owner = p_owner
      and m.matrix_user = v_agent_user_id
      and m.app_id is null;

    if v_agent_principal is null or v_agent_room is null then
      raise exception 'capture_decision_closed' using errcode = 'PT409';
    end if;

    perform atum_private.capture_create_command_row(
      v_job, v_agent_principal, v_agent_user_id, v_agent_room, 'offer'
    );
    v_rev := atum_private.capture_next_revision(p_owner);
    update atum_private.capture_jobs
    set state = 'command',
        status_revision = v_rev,
        updated_at = v_now
    where id = v_job.id
    returning * into v_job;

    return jsonb_build_object('job', atum_private.capture_job_json(v_job));
  end if;

  raise exception 'capture_decision_closed' using errcode = 'PT409';
end $$;

create function atum.capture_cancel(p_owner uuid, p_capture_id uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_job atum_private.capture_jobs;
  v_cmd atum_private.capture_commands;
  v_occ atum_private.cloud_occurrences;
  v_occ_found boolean := false;
  v_rev bigint;
begin
  if p_owner is null or not atum_private.cloud_owner_serial(p_owner) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;
  if p_capture_id is null then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  select * into v_job
  from atum_private.capture_jobs
  where owner = p_owner and capture_id = p_capture_id
  for update;
  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;

  select * into v_cmd
  from atum_private.capture_commands
  where owner = p_owner and capture_id = p_capture_id
  for update;
  if not found then
    raise exception 'capture_decision_closed' using errcode = 'PT409';
  end if;

  if v_cmd.state = 'cancelled' then
    return jsonb_build_object('state', 'cancelled');
  end if;

  if v_cmd.state = 'queued' then
    update atum_private.capture_commands
    set state = 'cancelled',
        cancelled_at = v_now,
        updated_at = v_now
    where owner = p_owner and capture_id = p_capture_id and state = 'queued';

    v_rev := atum_private.capture_next_revision(p_owner);
    update atum_private.capture_jobs
    set state = 'delivering',
        delivery_route = 'inbox',
        delivery_receipt_code = 'R9',
        delivery_agent_user_id = v_cmd.agent_user_id,
        delivery_next_attempt_at = v_now,
        delivery_deadline_at = v_now + interval '24 hours',
        status_revision = v_rev,
        updated_at = v_now
    where id = v_job.id;

    return jsonb_build_object('state', 'cancelled');
  end if;

  -- state = 'dispatching': forward stop through the existing DA occurrence stop path.
  select * into v_occ
  from atum_private.cloud_occurrences
  where agent = v_cmd.agent
    and schedule_id = v_cmd.schedule_id
    and occurrence_at_ms = v_cmd.occurrence_at_ms
  for update;
  v_occ_found := found;

  if v_occ_found and v_occ.state in ('completed', 'skipped') then
    raise exception 'capture_decision_closed' using errcode = 'PT409';
  end if;

  update atum_private.capture_commands
  set stop_requested_at = coalesce(stop_requested_at, v_now),
      updated_at = v_now
  where owner = p_owner and capture_id = p_capture_id;

  if v_occ_found then
    perform atum.cloud_stop_turn(p_owner, v_occ.agent, v_occ.room, '$atum-occurrence-' || v_occ.id::text);
  else
    -- Stop arrived before occurrence claim: mark terminal, purge key, and bump revision
    -- so capture_status immediately surfaces the stopped outcome.
    if v_cmd.stop_requested_at is null then
      v_rev := atum_private.capture_next_revision(p_owner);
      update atum_private.capture_jobs
      set status_revision = v_rev,
          terminal_at = coalesce(terminal_at, v_now),
          updated_at = v_now
      where id = v_job.id and state = 'command';
    end if;
    perform atum_private.capture_purge_grant_key(v_job.id, v_now);
  end if;

  return jsonb_build_object('state', 'stop_requested');
end $$;

create function atum.capture_revoke_grant(p_owner uuid, p_capture_id uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_job atum_private.capture_jobs;
  v_grant atum_private.capture_grants;
  v_cmd atum_private.capture_commands;
  v_occ atum_private.cloud_occurrences;
  v_occ_found boolean := false;
  v_rev bigint;
begin
  if p_owner is null or not atum_private.cloud_owner_serial(p_owner) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;
  if p_capture_id is null then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  select * into v_job
  from atum_private.capture_jobs
  where owner = p_owner and capture_id = p_capture_id
  for update;
  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;

  select * into v_grant
  from atum_private.capture_grants
  where job_id = v_job.id
  for update;

  update atum_private.capture_grants
  set revoked_at = coalesce(revoked_at, v_now),
      sealed_key_material = null,
      purged_at = coalesce(purged_at, v_now)
  where job_id = v_job.id;

  if v_job.state in ('received', 'transcribing', 'routing', 'needs_confirmation', 'delivering') then
    v_rev := atum_private.capture_next_revision(p_owner);
    update atum_private.capture_jobs
    set state = 'failed',
        failure_reason = 'revoked',
        lease_token_digest = null,
        lease_expires_at = null,
        candidate_agent_user_ids = null,
        confirmation_expires_at = null,
        delivery_next_attempt_at = null,
        offer_agent_user_id = null,
        offer_expires_at = null,
        terminal_at = v_now,
        status_revision = v_rev,
        updated_at = v_now
    where id = v_job.id
    returning * into v_job;
  elsif v_job.state = 'command' then
    select * into v_cmd
    from atum_private.capture_commands
    where owner = p_owner and capture_id = p_capture_id
    for update;

    if found and v_cmd.state = 'queued' then
      update atum_private.capture_commands
      set state = 'cancelled',
          cancelled_at = v_now,
          updated_at = v_now
      where owner = p_owner and capture_id = p_capture_id and state = 'queued';

      v_rev := atum_private.capture_next_revision(p_owner);
      update atum_private.capture_jobs
      set state = 'failed',
          failure_reason = 'revoked',
          terminal_at = v_now,
          status_revision = v_rev,
          updated_at = v_now
      where id = v_job.id
      returning * into v_job;
    elsif found and v_cmd.state = 'dispatching' then
      select * into v_occ
      from atum_private.cloud_occurrences
      where agent = v_cmd.agent
        and schedule_id = v_cmd.schedule_id
        and occurrence_at_ms = v_cmd.occurrence_at_ms
      for update;
      v_occ_found := found;

      update atum_private.capture_commands
      set stop_requested_at = coalesce(stop_requested_at, v_now),
          updated_at = v_now
      where owner = p_owner and capture_id = p_capture_id;

      if v_occ_found and v_occ.state in ('claimed', 'dispatched') then
        perform atum.cloud_stop_turn(p_owner, v_occ.agent, v_occ.room, '$atum-occurrence-' || v_occ.id::text);
      elsif not v_occ_found and v_cmd.stop_requested_at is null then
        v_rev := atum_private.capture_next_revision(p_owner);
        update atum_private.capture_jobs
        set status_revision = v_rev,
            terminal_at = coalesce(terminal_at, v_now),
            updated_at = v_now
        where id = v_job.id and state = 'command'
        returning * into v_job;
      end if;
    end if;
  elsif v_job.state = 'done' and v_job.offer_agent_user_id is not null then
    update atum_private.capture_jobs
    set offer_agent_user_id = null,
        offer_expires_at = null,
        updated_at = v_now
    where id = v_job.id
    returning * into v_job;
  end if;

  return jsonb_build_object('revoked', true, 'job', atum_private.capture_job_json(v_job));
end $$;

create function atum.capture_set_aliases(
  p_owner uuid,
  p_agent_user_id text,
  p_aliases jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_agent uuid;
  v_len integer;
  v_idx integer;
  v_raw text;
  v_norm text;
  v_seen text[] := array[]::text[];
  v_raws text[] := array[]::text[];
  v_norms text[] := array[]::text[];
begin
  if p_owner is null or not atum_private.cloud_owner_serial(p_owner) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  if p_agent_user_id is null
     or p_agent_user_id !~ '^@[^\s:\x00-\x1f\x7f]+:(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(?::[0-9]{1,5})?$'
     or length(p_agent_user_id) > 255
     or p_aliases is null or jsonb_typeof(p_aliases) is distinct from 'array' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  v_len := jsonb_array_length(p_aliases);
  if v_len > 3 then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  select m.principal into v_agent
  from atum.matrix_agents m
  join atum.principals ap on ap.id = m.principal and ap.kind = 'agent' and ap.state = 'active'
  where m.owner = p_owner
    and m.matrix_user = p_agent_user_id
    and m.app_id is null
  for share;

  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;

  for v_idx in 0 .. v_len - 1 loop
    if jsonb_typeof(p_aliases->v_idx) is distinct from 'string' then
      raise exception 'capture_invalid_request' using errcode = 'PT400';
    end if;
    v_raw := btrim(p_aliases->>v_idx);
    if char_length(v_raw) not between 1 and 80 or v_raw ~ '[\x00-\x1f\x7f]' then
      raise exception 'capture_invalid_request' using errcode = 'PT400';
    end if;
    v_norm := atum_private.capture_normalize_name(v_raw);
    if char_length(v_norm) not between 2 and 40 then
      raise exception 'capture_invalid_request' using errcode = 'PT400';
    end if;
    if v_norm = any(v_seen) or atum_private.capture_is_filing_phrase(v_norm) then
      raise exception 'capture_alias_conflict' using errcode = 'PT409';
    end if;
    -- Refuse collision with any other active owned agent's display name.
    if exists (
      select 1
      from atum.matrix_agents m
      join atum.principals ap on ap.id = m.principal and ap.kind = 'agent' and ap.state = 'active'
      join atum.assistants a on a.owner_principal = m.owner and a.principal = m.principal and a.status = 'active'
      where m.owner = p_owner
        and m.app_id is null
        and m.principal <> v_agent
        and atum_private.capture_normalize_name(a.display_name) = v_norm
    ) then
      raise exception 'capture_alias_conflict' using errcode = 'PT409';
    end if;
    -- Refuse collision with any other owned agent's registered alias.
    if exists (
      select 1 from atum_private.capture_agent_aliases al
      where al.owner = p_owner and al.agent <> v_agent and al.normalized_alias = v_norm
    ) then
      raise exception 'capture_alias_conflict' using errcode = 'PT409';
    end if;

    v_seen := array_append(v_seen, v_norm);
    v_raws := array_append(v_raws, v_raw);
    v_norms := array_append(v_norms, v_norm);
  end loop;

  delete from atum_private.capture_agent_aliases
  where owner = p_owner and agent = v_agent;

  for v_idx in 1 .. v_len loop
    insert into atum_private.capture_agent_aliases (owner, agent, position, alias, normalized_alias, updated_at)
    values (p_owner, v_agent, v_idx::smallint, v_raws[v_idx], v_norms[v_idx], v_now);
  end loop;

  return jsonb_build_object(
    'agentUserId', p_agent_user_id,
    'aliases', coalesce(to_jsonb(v_raws), '[]'::jsonb)
  );
end $$;

-- ── 4. Jev, Worker, Routing, Delivery, Command-Source & Sweeper RPCs (P2) ───

-- Returns the stored System One request_sha256 for a capture-namespaced Jev
-- decision so Gateway detects digest drift on completed replays (§2.6).
create function atum.capture_jev_request_digest(
  p_owner uuid,
  p_room text,
  p_event text
) returns text
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_hash text;
begin
  if p_owner is null
     or p_room is null or p_room !~ '^!capture-[0-9a-f]{32}:capture\.atum\.invalid$'
     or p_event is null or p_event !~ '^\$(?:cmd|hint)-[0-9a-f]{32}$' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  select request_sha256 into v_hash
  from atum.matrix_group_routes
  where owner = p_owner
    and room = p_room
    and event = p_event
    and version = 1;

  return v_hash;
end $$;

-- Read-only routing context for an owner's active agents, aliases, and 1:1 rooms.
create function atum.capture_owner_agents_context(p_owner uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_active boolean;
  v_room text;
  v_agents jsonb;
begin
  if p_owner is null then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  select (kind = 'human' and state = 'active') into v_active
  from atum.principals
  where id = p_owner;

  if not coalesce(v_active, false) then
    return jsonb_build_object('active', false, 'captureRoomId', null, 'agents', '[]'::jsonb);
  end if;

  select room_id into v_room from atum_private.capture_rooms where owner = p_owner;

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'agentPrincipal', m.principal,
        'agentUserId', m.matrix_user,
        'displayName', a.display_name,
        'normalizedName', atum_private.capture_normalize_name(a.display_name),
        'canonicalRoomId', cr.room_id,
        'aliases', coalesce((
          select jsonb_agg(al.alias order by al.position asc)
          from atum_private.capture_agent_aliases al
          where al.owner = p_owner and al.agent = m.principal
        ), '[]'::jsonb),
        'normalizedAliases', coalesce((
          select jsonb_agg(al.normalized_alias order by al.position asc)
          from atum_private.capture_agent_aliases al
          where al.owner = p_owner and al.agent = m.principal
        ), '[]'::jsonb)
      )
      order by m.matrix_user collate "C"
    ),
    '[]'::jsonb
  ) into v_agents
  from atum.matrix_agents m
  join atum.principals ap on ap.id = m.principal and ap.kind = 'agent' and ap.state = 'active'
  join atum.assistants a on a.owner_principal = m.owner and a.principal = m.principal and a.status = 'active'
  left join atum_private.canonical_rooms cr on cr.owner = m.owner and cr.agent = m.principal
  where m.owner = p_owner
    and m.app_id is null;

  return jsonb_build_object(
    'active', true,
    'captureRoomId', v_room,
    'agents', v_agents
  );
end $$;

-- Global capture worker pool claim (oldest eligible job, FOR UPDATE SKIP LOCKED).
-- Allows owners with zero agents to be claimed and transcribed by any enabled executor.
create function atum.capture_worker_claim(
  p_controller uuid,
  p_credential_digest text,
  p_executor uuid,
  p_lease_token_digest text,
  p_lease_seconds integer default 300
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_job atum_private.capture_jobs;
  v_grant atum_private.capture_grants;
  v_rev bigint;
  v_lease_exp timestamptz;
begin
  if p_controller is null or p_executor is null
     or p_credential_digest is null or p_credential_digest !~ '^[a-f0-9]{64}$'
     or p_lease_token_digest is null or p_lease_token_digest !~ '^[a-f0-9]{64}$'
     or p_lease_seconds is null or p_lease_seconds not between 30 and 900 then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select j.* into v_job
  from atum_private.capture_jobs j
  join atum_private.capture_grants g on g.job_id = j.id
  join atum.principals op on op.id = j.owner and op.kind = 'human' and op.state = 'active'
  where g.revoked_at is null
    and g.expires_at > v_now
    and g.sealed_key_material is not null
    and (
      j.state = 'received'
      or (j.state = 'transcribing' and j.lease_expires_at <= v_now and j.attempt_count < 2)
    )
  order by j.created_at asc, j.id asc
  for update of j skip locked
  limit 1;

  if not found then
    return jsonb_build_object('job', null);
  end if;

  select * into v_grant from atum_private.capture_grants where job_id = v_job.id for share;
  if not found or v_grant.revoked_at is not null or v_grant.expires_at <= v_now or v_grant.sealed_key_material is null then
    return jsonb_build_object('job', null);
  end if;
  v_lease_exp := least(v_grant.expires_at, v_now + make_interval(secs => p_lease_seconds));
  v_rev := case when v_job.state = 'received'
    then atum_private.capture_next_revision(v_job.owner)
    else v_job.status_revision end;

  update atum_private.capture_jobs
  set state = 'transcribing',
      status_revision = v_rev,
      worker_controller = p_controller,
      worker_executor = p_executor,
      lease_token_digest = p_lease_token_digest,
      lease_expires_at = v_lease_exp,
      attempt_count = attempt_count + 1,
      updated_at = v_now
  where id = v_job.id
  returning * into v_job;

  return jsonb_build_object(
    'job', jsonb_build_object(
      'jobId', v_job.id,
      'leaseExpiresAt', atum_private.capture_iso_utc(v_job.lease_expires_at),
      'grant', atum_private.capture_grant_json(v_grant)
    )
  );
end $$;

-- Recheck grant, owner, job state and lease before releasing KMS-sealed key material.
create function atum.capture_worker_release_key(
  p_controller uuid,
  p_credential_digest text,
  p_job_id uuid,
  p_lease_token_digest text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_owner uuid;
  v_job atum_private.capture_jobs;
  v_grant atum_private.capture_grants;
begin
  if p_controller is null or p_job_id is null
     or p_credential_digest is null or p_credential_digest !~ '^[a-f0-9]{64}$'
     or p_lease_token_digest is null or p_lease_token_digest !~ '^[a-f0-9]{64}$' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select owner into v_owner from atum_private.capture_jobs where id = p_job_id;
  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;
  if not atum_private.cloud_owner_serial(v_owner) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select * into v_job from atum_private.capture_jobs where id = p_job_id for share;
  select * into v_grant from atum_private.capture_grants where job_id = p_job_id for share;

  if v_grant.revoked_at is not null then
    raise exception 'capture_grant_revoked' using errcode = 'PT409';
  end if;
  if v_job.state in ('done', 'failed') or v_grant.expires_at <= v_now or v_grant.sealed_key_material is null then
    raise exception 'capture_grant_expired' using errcode = 'PT409';
  end if;
  if v_job.state <> 'transcribing'
     or v_job.worker_controller is distinct from p_controller
     or v_job.lease_token_digest is null
     or not atum_private.cloud_digest_equal(v_job.lease_token_digest, p_lease_token_digest)
     or v_job.lease_expires_at is null
     or v_job.lease_expires_at <= v_now then
    raise exception 'capture_lease_lost' using errcode = 'PT409';
  end if;

  return jsonb_build_object(
    'mxc', v_grant.mxc,
    'sha256', v_grant.sha256,
    'bytes', v_grant.bytes,
    'sealedKeyMaterial', v_grant.sealed_key_material,
    'binding', jsonb_build_object(
      'owner', v_grant.owner,
      'verifiedDeviceId', v_grant.verified_device_id,
      'captureId', v_grant.capture_id,
      'roomId', v_grant.room_id,
      'eventId', v_grant.event_id,
      'mxc', v_grant.mxc,
      'sha256', v_grant.sha256,
      'bytes', v_grant.bytes
    )
  );
end $$;

create function atum.capture_worker_renew_lease(
  p_controller uuid,
  p_credential_digest text,
  p_job_id uuid,
  p_lease_token_digest text,
  p_lease_seconds integer default 300
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_owner uuid;
  v_job atum_private.capture_jobs;
  v_grant atum_private.capture_grants;
  v_lease_exp timestamptz;
begin
  if p_controller is null or p_job_id is null
     or p_credential_digest is null or p_credential_digest !~ '^[a-f0-9]{64}$'
     or p_lease_token_digest is null or p_lease_token_digest !~ '^[a-f0-9]{64}$'
     or p_lease_seconds is null or p_lease_seconds not between 30 and 900 then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select owner into v_owner from atum_private.capture_jobs where id = p_job_id;
  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;
  if not atum_private.cloud_owner_serial(v_owner) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select * into v_job from atum_private.capture_jobs where id = p_job_id for update;
  select * into v_grant from atum_private.capture_grants where job_id = p_job_id for share;

  if v_grant.revoked_at is not null then
    raise exception 'capture_grant_revoked' using errcode = 'PT409';
  end if;
  if v_job.state in ('done', 'failed') or v_grant.expires_at <= v_now then
    raise exception 'capture_grant_expired' using errcode = 'PT409';
  end if;
  if v_job.state <> 'transcribing'
     or v_job.worker_controller is distinct from p_controller
     or v_job.lease_token_digest is null
     or not atum_private.cloud_digest_equal(v_job.lease_token_digest, p_lease_token_digest)
     or v_job.lease_expires_at is null
     or v_job.lease_expires_at <= v_now then
    raise exception 'capture_lease_lost' using errcode = 'PT409';
  end if;

  v_lease_exp := least(v_grant.expires_at, v_now + make_interval(secs => p_lease_seconds));
  update atum_private.capture_jobs
  set lease_expires_at = v_lease_exp,
      updated_at = v_now
  where id = v_job.id;

  return jsonb_build_object(
    'state', 'transcribing',
    'leaseExpiresAt', atum_private.capture_iso_utc(v_lease_exp)
  );
end $$;

create function atum.capture_worker_fail_media_mismatch(
  p_controller uuid,
  p_credential_digest text,
  p_job_id uuid,
  p_lease_token_digest text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_owner uuid;
  v_job atum_private.capture_jobs;
  v_grant atum_private.capture_grants;
  v_rev bigint;
begin
  if p_controller is null or p_job_id is null
     or p_credential_digest is null or p_credential_digest !~ '^[a-f0-9]{64}$'
     or p_lease_token_digest is null or p_lease_token_digest !~ '^[a-f0-9]{64}$' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select owner into v_owner from atum_private.capture_jobs where id = p_job_id;
  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;
  if not atum_private.cloud_owner_serial(v_owner) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select * into v_job from atum_private.capture_jobs where id = p_job_id for update;
  select * into v_grant from atum_private.capture_grants where job_id = p_job_id for update;

  if v_grant.revoked_at is not null then
    raise exception 'capture_grant_revoked' using errcode = 'PT409';
  end if;
  if v_job.state in ('done', 'failed') or v_grant.expires_at <= v_now then
    raise exception 'capture_grant_expired' using errcode = 'PT409';
  end if;
  if v_job.state <> 'transcribing'
     or v_job.worker_controller is distinct from p_controller
     or v_job.lease_token_digest is null
     or not atum_private.cloud_digest_equal(v_job.lease_token_digest, p_lease_token_digest)
     or v_job.lease_expires_at is null
     or v_job.lease_expires_at <= v_now then
    raise exception 'capture_lease_lost' using errcode = 'PT409';
  end if;

  v_rev := atum_private.capture_next_revision(v_owner);
  update atum_private.capture_jobs
  set state = 'failed',
      failure_reason = 'media_mismatch',
      lease_token_digest = null,
      lease_expires_at = null,
      terminal_at = v_now,
      status_revision = v_rev,
      updated_at = v_now
  where id = v_job.id;

  perform atum_private.capture_purge_grant_key(v_job.id, v_now);

  return jsonb_build_object('state', 'failed', 'reason', 'media_mismatch');
end $$;

create function atum.capture_worker_submit_transcript(
  p_controller uuid,
  p_credential_digest text,
  p_job_id uuid,
  p_lease_token_digest text,
  p_input jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_owner uuid;
  v_job atum_private.capture_jobs;
  v_grant atum_private.capture_grants;
  v_text text;
  v_language text;
  v_duration_s double precision;
  v_segments jsonb;
  v_model text;
  v_hash text;
  v_rev bigint;
begin
  if p_controller is null or p_job_id is null
     or p_credential_digest is null or p_credential_digest !~ '^[a-f0-9]{64}$'
     or p_lease_token_digest is null or p_lease_token_digest !~ '^[a-f0-9]{64}$'
     or p_input is null or jsonb_typeof(p_input) is distinct from 'object' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  if exists (
    select 1 from jsonb_object_keys(p_input) k
    where k not in ('text', 'language', 'durationS', 'segments', 'model')
  )
     or jsonb_typeof(p_input->'text') is distinct from 'string'
     or (p_input ? 'language' and jsonb_typeof(p_input->'language') not in ('string', 'null'))
     or not (p_input ? 'language')
     or jsonb_typeof(p_input->'durationS') is distinct from 'number'
     or jsonb_typeof(p_input->'segments') is distinct from 'array'
     or jsonb_typeof(p_input->'model') is distinct from 'string'
     or char_length(p_input->>'model') = 0 then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  v_text := p_input->>'text';
  v_language := case when jsonb_typeof(p_input->'language') = 'null' then null else p_input->>'language' end;
  if v_language is not null and char_length(v_language) = 0 then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  v_duration_s := (p_input->>'durationS')::double precision;
  if v_duration_s < 0 or v_duration_s > 600 then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  v_segments := p_input->'segments';
  v_model := p_input->>'model';

  select owner into v_owner from atum_private.capture_jobs where id = p_job_id;
  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;
  if not atum_private.cloud_owner_serial(v_owner) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select * into v_job from atum_private.capture_jobs where id = p_job_id for update;
  select * into v_grant from atum_private.capture_grants where job_id = p_job_id for share;

  if v_grant.revoked_at is not null then
    raise exception 'capture_grant_revoked' using errcode = 'PT409';
  end if;
  if v_job.state in ('done', 'failed') or v_grant.expires_at <= v_now then
    raise exception 'capture_grant_expired' using errcode = 'PT409';
  end if;
  if v_job.state <> 'transcribing'
     or v_job.worker_controller is distinct from p_controller
     or v_job.lease_token_digest is null
     or not atum_private.cloud_digest_equal(v_job.lease_token_digest, p_lease_token_digest)
     or v_job.lease_expires_at is null
     or v_job.lease_expires_at <= v_now then
    raise exception 'capture_lease_lost' using errcode = 'PT409';
  end if;

  v_hash := atum_private.capture_hex_hash(v_text);
  v_rev := atum_private.capture_next_revision(v_owner);

  update atum_private.capture_jobs
  set state = 'routing',
      transcript = v_text,
      transcript_sha256 = v_hash,
      transcript_language = v_language,
      transcript_duration_s = v_duration_s,
      transcript_segments = v_segments,
      transcript_model = v_model,
      transcribed_at = v_now,
      lease_token_digest = null,
      lease_expires_at = null,
      status_revision = v_rev,
      updated_at = v_now
  where id = v_job.id;

  return jsonb_build_object('state', 'routing', 'transcriptSha256', v_hash);
end $$;

create function atum.capture_worker_instruction(
  p_controller uuid,
  p_credential_digest text,
  p_job_id uuid,
  p_executor uuid,
  p_lease_token uuid
) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_job atum_private.capture_jobs;
  v_grant atum_private.capture_grants;
  v_cmd atum_private.capture_commands;
  v_occ atum_private.cloud_occurrences;
begin
  if p_controller is null or p_job_id is null or p_executor is null or p_lease_token is null
     or p_credential_digest is null or p_credential_digest !~ '^[a-f0-9]{64}$' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select * into v_job from atum_private.capture_jobs where id = p_job_id;
  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;
  perform 1 from atum.principals where id = v_job.owner and kind = 'human' and state = 'active';
  if not found then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select * into v_grant from atum_private.capture_grants where job_id = v_job.id;
  if v_grant.revoked_at is not null then
    raise exception 'capture_grant_revoked' using errcode = 'PT409';
  end if;
  if v_grant.expires_at <= v_now then
    raise exception 'capture_grant_expired' using errcode = 'PT409';
  end if;

  select * into v_cmd from atum_private.capture_commands where job_id = v_job.id;
  if not found or v_cmd.state <> 'dispatching' or v_cmd.stop_requested_at is not null then
    raise exception 'capture_decision_closed' using errcode = 'PT409';
  end if;

  if not exists (
    select 1
    from atum_private.cloud_enrollments e
    join atum_private.matrix_executor_leases l on l.agent = e.agent
    where e.owner = v_cmd.owner
      and e.agent = v_cmd.agent
      and e.executor = p_executor
      and e.controller = p_controller
      and e.kind = 'cloud'
      and e.state = 'active'
      and e.trust = 'trusted'
      and l.executor = p_executor
      and l.token = p_lease_token
      and l.expires_at > v_now
  ) then
    raise exception 'capture_lease_lost' using errcode = 'PT409';
  end if;

  select * into v_occ
  from atum_private.cloud_occurrences
  where agent = v_cmd.agent
    and schedule_id = v_cmd.schedule_id
    and occurrence_at_ms = v_cmd.occurrence_at_ms;
  if not found or v_occ.state not in ('claimed', 'dispatched') then
    raise exception 'capture_decision_closed' using errcode = 'PT409';
  end if;
  if exists (
    select 1 from atum_private.cloud_turn_stops s
    where s.owner = v_cmd.owner
      and s.agent = v_cmd.agent
      and s.room = v_occ.room
      and s.event = '$atum-occurrence-' || v_occ.id::text
  ) then
    raise exception 'capture_decision_closed' using errcode = 'PT409';
  end if;

  if v_job.transcript is null or length(v_job.transcript) = 0 then
    raise exception 'capture_decision_closed' using errcode = 'PT409';
  end if;

  return jsonb_build_object(
    'text', v_job.transcript,
    'recordedAt', atum_private.capture_iso_utc(v_job.recorded_at)
  );
end $$;

create function atum.capture_route_apply(p_job_id uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_owner uuid;
  v_job atum_private.capture_jobs;
  v_grant atum_private.capture_grants;
  v_outcome text;
  v_route text;
  v_code text;
  v_agent_user_id text;
  v_offer_agent text;
  v_candidates jsonb;
  v_agent_principal uuid;
  v_agent_room text;
  v_rev bigint;
begin
  if p_job_id is null or p_input is null or jsonb_typeof(p_input) is distinct from 'object' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  select owner into v_owner from atum_private.capture_jobs where id = p_job_id;
  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;

  -- Acquire owner lock; if owner is no longer active, abort with zero side effects (§2.5 rule 0).
  perform pg_advisory_xact_lock(hashtextextended('cloud-authority-owner:' || v_owner::text, 159));
  select * into v_job from atum_private.capture_jobs where id = p_job_id for update;
  select * into v_grant from atum_private.capture_grants where job_id = p_job_id for update;

  if not exists (select 1 from atum.principals where id = v_owner and kind = 'human' and state = 'active') then
    if v_job.state not in ('done', 'failed') then
      v_rev := atum_private.capture_next_revision(v_owner);
      update atum_private.capture_jobs
      set state = 'failed',
          failure_reason = 'aborted',
          terminal_at = v_now,
          status_revision = v_rev,
          updated_at = v_now
      where id = v_job.id
      returning * into v_job;
      perform atum_private.capture_purge_grant_key(v_job.id, v_now);
    end if;
    return jsonb_build_object('job', atum_private.capture_job_json(v_job));
  end if;

  if v_grant.revoked_at is not null then
    raise exception 'capture_grant_revoked' using errcode = 'PT409';
  end if;
  if v_job.state <> 'routing' then
    raise exception 'capture_decision_closed' using errcode = 'PT409';
  end if;

  v_outcome := p_input->>'outcome';
  if v_outcome = 'abort' then
    v_rev := atum_private.capture_next_revision(v_owner);
    update atum_private.capture_jobs
    set state = 'failed',
        failure_reason = 'aborted',
        terminal_at = v_now,
        status_revision = v_rev,
        updated_at = v_now
    where id = v_job.id
    returning * into v_job;
    perform atum_private.capture_purge_grant_key(v_job.id, v_now);
    return jsonb_build_object('job', atum_private.capture_job_json(v_job));
  end if;

  if v_outcome = 'deliver' then
    v_route := p_input->>'route';
    v_code := p_input->>'receiptCode';
    v_offer_agent := p_input->>'offerAgentUserId';
    v_agent_user_id := p_input->>'agentUserId';

    if v_route not in ('inbox', 'drive', 'inbox_untranscribed')
       or v_code not in ('R1', 'R1b', 'R1c', 'R2', 'R4', 'R5')
       or (v_code in ('R1b', 'R1c') and (v_offer_agent is null or length(v_offer_agent) = 0))
       or (v_code not in ('R1b', 'R1c') and v_offer_agent is not null)
       or (v_code = 'R5' and (v_agent_user_id is null or length(v_agent_user_id) = 0)) then
      raise exception 'capture_invalid_request' using errcode = 'PT400';
    end if;

    v_rev := atum_private.capture_next_revision(v_owner);
    update atum_private.capture_jobs
    set state = 'delivering',
        delivery_route = v_route,
        delivery_receipt_code = v_code,
        delivery_agent_user_id = v_agent_user_id,
        offer_agent_user_id = v_offer_agent,
        offer_expires_at = case when v_offer_agent is not null then v_now + interval '24 hours' else null end,
        delivery_next_attempt_at = v_now,
        delivery_deadline_at = v_now + interval '24 hours',
        status_revision = v_rev,
        updated_at = v_now
    where id = v_job.id
    returning * into v_job;
    return jsonb_build_object('job', atum_private.capture_job_json(v_job));
  end if;

  if v_outcome = 'needs_confirmation' then
    v_candidates := p_input->'candidateAgentUserIds';
    if v_candidates is null or jsonb_typeof(v_candidates) is distinct from 'array'
       or jsonb_array_length(v_candidates) not between 1 and 5
       or v_job.transcript is null or length(v_job.transcript) = 0
       or exists (
         select 1 from jsonb_array_elements(v_candidates) el
         where jsonb_typeof(el) is distinct from 'string'
       )
       or (select count(distinct x) from jsonb_array_elements_text(v_candidates) x)
          <> jsonb_array_length(v_candidates) then
      raise exception 'capture_invalid_request' using errcode = 'PT400';
    end if;

    v_rev := atum_private.capture_next_revision(v_owner);
    update atum_private.capture_jobs
    set state = 'needs_confirmation',
        candidate_agent_user_ids = v_candidates,
        confirmation_expires_at = v_now + interval '24 hours',
        status_revision = v_rev,
        updated_at = v_now
    where id = v_job.id
    returning * into v_job;
    return jsonb_build_object('job', atum_private.capture_job_json(v_job));
  end if;

  if v_outcome = 'command' then
    -- Server-side defense-in-depth: hands-free commands strictly require deviceBound = true.
    if not v_job.device_bound then
      raise exception 'capture_forbidden' using errcode = 'PT403';
    end if;
    v_agent_user_id := p_input->>'agentUserId';
    if v_agent_user_id is null or length(v_agent_user_id) = 0 then
      raise exception 'capture_invalid_request' using errcode = 'PT400';
    end if;

    select m.principal, cr.room_id
    into v_agent_principal, v_agent_room
    from atum.matrix_agents m
    join atum.principals ap on ap.id = m.principal and ap.kind = 'agent' and ap.state = 'active'
    left join atum_private.canonical_rooms cr on cr.owner = m.owner and cr.agent = m.principal
    where m.owner = v_owner
      and m.matrix_user = v_agent_user_id
      and m.app_id is null;

    v_rev := atum_private.capture_next_revision(v_owner);
    if v_agent_principal is null or v_agent_room is null then
      -- No canonical 1:1 room or unavailable agent → R5 Inbox fallback (§2.7).
      update atum_private.capture_jobs
      set state = 'delivering',
          delivery_route = 'inbox',
          delivery_receipt_code = 'R5',
          delivery_agent_user_id = v_agent_user_id,
          delivery_next_attempt_at = v_now,
          delivery_deadline_at = v_now + interval '24 hours',
          status_revision = v_rev,
          updated_at = v_now
      where id = v_job.id
      returning * into v_job;
      return jsonb_build_object('job', atum_private.capture_job_json(v_job));
    end if;

    perform atum_private.capture_create_command_row(
      v_job, v_agent_principal, v_agent_user_id, v_agent_room, 'hands_free'
    );
    update atum_private.capture_jobs
    set state = 'command',
        status_revision = v_rev,
        updated_at = v_now
    where id = v_job.id
    returning * into v_job;
    return jsonb_build_object('job', atum_private.capture_job_json(v_job));
  end if;

  raise exception 'capture_invalid_request' using errcode = 'PT400';
end $$;

create function atum.capture_delivery_complete(p_job_id uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_owner uuid;
  v_job atum_private.capture_jobs;
  v_grant atum_private.capture_grants;
  v_action text;
  v_title text;
  v_path text;
  v_receipt jsonb;
  v_next_at timestamptz;
  v_rev bigint;
begin
  if p_job_id is null or p_input is null or jsonb_typeof(p_input) is distinct from 'object' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  select owner into v_owner from atum_private.capture_jobs where id = p_job_id;
  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;
  if not atum_private.cloud_owner_serial(v_owner) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select * into v_job from atum_private.capture_jobs where id = p_job_id for update;
  select * into v_grant from atum_private.capture_grants where job_id = p_job_id for update;

  if v_grant.revoked_at is not null then
    raise exception 'capture_grant_revoked' using errcode = 'PT409';
  end if;
  if v_job.state <> 'delivering' then
    raise exception 'capture_decision_closed' using errcode = 'PT409';
  end if;

  v_action := p_input->>'action';
  if v_action = 'ack' then
    v_title := p_input->>'title';
    v_path := p_input->>'path';
    if v_title is null or length(v_title) = 0 or v_path is null or length(v_path) = 0 then
      raise exception 'capture_invalid_request' using errcode = 'PT400';
    end if;

    if v_job.delivery_receipt_code = 'R2' then
      if v_path !~ '^Voice notes/[0-9]{4}-(?:0[1-9]|1[0-2])/[^/\\:*?"<>|\x00-\x1f\x7f]+\.md$' then
        raise exception 'capture_invalid_request' using errcode = 'PT400';
      end if;
      v_receipt := jsonb_build_object(
        'code', 'R2', 'route', 'drive', 'title', v_title, 'path', v_path
      );
    else
      if v_path !~ '^Brain/0\. Inbox/[^/\\:*?"<>|\x00-\x1f\x7f]+\.md$' then
        raise exception 'capture_invalid_request' using errcode = 'PT400';
      end if;
      if v_job.delivery_receipt_code in ('R1b', 'R1c') then
        v_receipt := jsonb_build_object(
          'code', v_job.delivery_receipt_code,
          'route', 'inbox',
          'title', v_title,
          'path', v_path,
          'offer', jsonb_build_object(
            'agentUserId', v_job.offer_agent_user_id,
            'expiresAt', atum_private.capture_iso_utc(v_job.offer_expires_at)
          )
        );
      elsif v_job.delivery_receipt_code in ('R5', 'R9') then
        v_receipt := jsonb_build_object(
          'code', v_job.delivery_receipt_code,
          'route', 'inbox',
          'title', v_title,
          'path', v_path,
          'agentUserId', v_job.delivery_agent_user_id
        );
      elsif v_job.delivery_receipt_code = 'R4' then
        v_receipt := jsonb_build_object(
          'code', 'R4', 'route', 'inbox_untranscribed', 'title', v_title, 'path', v_path
        );
      else
        v_receipt := jsonb_build_object(
          'code', 'R1', 'route', 'inbox', 'title', v_title, 'path', v_path
        );
      end if;
    end if;

    v_rev := atum_private.capture_next_revision(v_owner);
    update atum_private.capture_jobs
    set state = 'done',
        delivery_title = v_title,
        delivery_path = v_path,
        receipt = v_receipt,
        delivery_next_attempt_at = null,
        terminal_at = v_now,
        status_revision = v_rev,
        updated_at = v_now
    where id = v_job.id
    returning * into v_job;

    perform atum_private.capture_purge_grant_key(v_job.id, v_now);
    return jsonb_build_object('job', atum_private.capture_job_json(v_job));
  end if;

  if v_action = 'retry' then
    if p_input->>'nextAttemptAt' is not null then
      begin
        v_next_at := (p_input->>'nextAttemptAt')::timestamptz;
      exception when invalid_datetime_format or datetime_field_overflow then
        raise exception 'capture_invalid_request' using errcode = 'PT400';
      end;
    else
      v_next_at := v_now + interval '30 seconds';
    end if;
    if v_job.delivery_deadline_at is not null and v_next_at >= v_job.delivery_deadline_at then
      v_rev := atum_private.capture_next_revision(v_owner);
      update atum_private.capture_jobs
      set state = 'failed',
          failure_reason = 'drive',
          delivery_attempts = delivery_attempts + 1,
          delivery_next_attempt_at = null,
          terminal_at = v_now,
          status_revision = v_rev,
          updated_at = v_now
      where id = v_job.id
      returning * into v_job;
      perform atum_private.capture_purge_grant_key(v_job.id, v_now);
    else
      update atum_private.capture_jobs
      set delivery_attempts = delivery_attempts + 1,
          delivery_next_attempt_at = v_next_at,
          updated_at = v_now
      where id = v_job.id
      returning * into v_job;
    end if;
    return jsonb_build_object('job', atum_private.capture_job_json(v_job));
  end if;

  if v_action = 'fail' then
    v_rev := atum_private.capture_next_revision(v_owner);
    update atum_private.capture_jobs
    set state = 'failed',
        failure_reason = 'drive',
        delivery_attempts = delivery_attempts + 1,
        delivery_next_attempt_at = null,
        terminal_at = v_now,
        status_revision = v_rev,
        updated_at = v_now
    where id = v_job.id
    returning * into v_job;
    perform atum_private.capture_purge_grant_key(v_job.id, v_now);
    return jsonb_build_object('job', atum_private.capture_job_json(v_job));
  end if;

  raise exception 'capture_invalid_request' using errcode = 'PT400';
end $$;

create function atum.capture_commands_ready(
  p_controller uuid,
  p_credential_digest text,
  p_executor uuid,
  p_lease_token uuid
) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_enrollment atum_private.cloud_enrollments;
  v_commands jsonb;
begin
  if p_controller is null or p_executor is null or p_lease_token is null
     or p_credential_digest is null or p_credential_digest !~ '^[a-f0-9]{64}$' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select e.* into v_enrollment
  from atum_private.cloud_enrollments e
  join atum_private.matrix_executor_leases l on l.agent = e.agent
  where e.controller = p_controller
    and e.executor = p_executor
    and e.kind = 'cloud'
    and e.state = 'active'
    and e.trust = 'trusted'
    and l.executor = p_executor
    and l.token = p_lease_token
    and l.expires_at > v_now;

  if not found then
    raise exception 'capture_lease_lost' using errcode = 'PT409';
  end if;

  select coalesce(
    jsonb_agg(atum_private.capture_command_decision_json(c) order by c.decided_at asc),
    '[]'::jsonb
  ) into v_commands
  from atum_private.capture_commands c
  join atum_private.capture_grants g on g.job_id = c.job_id
  join atum.principals op on op.id = c.owner and op.kind = 'human' and op.state = 'active'
  where c.agent = v_enrollment.agent
    and c.owner = v_enrollment.owner
    and g.revoked_at is null
    and g.expires_at > v_now
    and (
      c.state = 'queued'
      or (
        c.state = 'dispatching'
        and c.stop_requested_at is null
        and c.occurrence_id is null
        and not exists (
          select 1 from atum_private.cloud_occurrences o
          where o.agent = c.agent
            and o.schedule_id = c.schedule_id
            and o.occurrence_at_ms = c.occurrence_at_ms
        )
      )
    );

  return jsonb_build_object('commands', v_commands);
end $$;

create function atum.capture_command_record_notice(
  p_controller uuid,
  p_credential_digest text,
  p_executor uuid,
  p_lease_token uuid,
  p_capture_id uuid,
  p_event_id text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := date_trunc('milliseconds', clock_timestamp());
  v_enrollment atum_private.cloud_enrollments;
  v_cmd atum_private.capture_commands;
  v_grant atum_private.capture_grants;
  v_rev bigint;
begin
  if p_controller is null or p_executor is null or p_lease_token is null or p_capture_id is null
     or p_credential_digest is null or p_credential_digest !~ '^[a-f0-9]{64}$'
     or p_event_id is null or p_event_id !~ '^\$[!-~]+$' or length(p_event_id) > 1024 then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select e.* into v_enrollment
  from atum_private.cloud_enrollments e
  join atum_private.matrix_executor_leases l on l.agent = e.agent
  where e.controller = p_controller
    and e.executor = p_executor
    and e.kind = 'cloud'
    and e.state = 'active'
    and e.trust = 'trusted'
    and l.executor = p_executor
    and l.token = p_lease_token
    and l.expires_at > v_now;
  if not found then
    raise exception 'capture_lease_lost' using errcode = 'PT409';
  end if;

  if not atum_private.cloud_owner_serial(v_enrollment.owner) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select * into v_cmd
  from atum_private.capture_commands
  where owner = v_enrollment.owner
    and capture_id = p_capture_id
    and agent = v_enrollment.agent
  for update;
  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;

  select * into v_grant from atum_private.capture_grants where job_id = v_cmd.job_id for share;
  if v_grant.revoked_at is not null then
    raise exception 'capture_grant_revoked' using errcode = 'PT409';
  end if;
  if v_grant.expires_at <= v_now then
    raise exception 'capture_grant_expired' using errcode = 'PT409';
  end if;

  if v_cmd.source <> 'hands_free' or v_cmd.state <> 'queued' then
    raise exception 'capture_decision_closed' using errcode = 'PT409';
  end if;

  if v_cmd.notice_event is not null then
    if v_cmd.notice_event = p_event_id then
      return atum_private.capture_command_decision_json(v_cmd);
    end if;
    raise exception 'capture_conflict' using errcode = 'PT409';
  end if;

  v_now := greatest(v_now, v_cmd.decided_at);
  update atum_private.capture_commands
  set notice_event = p_event_id,
      notice_at = v_now,
      dispatch_after = v_now + interval '10 seconds',
      updated_at = v_now
  where owner = v_cmd.owner and capture_id = v_cmd.capture_id
  returning * into v_cmd;

  v_rev := atum_private.capture_next_revision(v_cmd.owner);
  update atum_private.capture_jobs
  set status_revision = v_rev,
      updated_at = v_now
  where id = v_cmd.job_id and state = 'command';

  return atum_private.capture_command_decision_json(v_cmd);
end $$;

create function atum.capture_command_dispatch(
  p_controller uuid,
  p_credential_digest text,
  p_executor uuid,
  p_lease_token uuid,
  p_capture_id uuid
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_enrollment atum_private.cloud_enrollments;
  v_cmd atum_private.capture_commands;
  v_grant atum_private.capture_grants;
begin
  if p_controller is null or p_executor is null or p_lease_token is null or p_capture_id is null
     or p_credential_digest is null or p_credential_digest !~ '^[a-f0-9]{64}$' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select e.* into v_enrollment
  from atum_private.cloud_enrollments e
  join atum_private.matrix_executor_leases l on l.agent = e.agent
  where e.controller = p_controller
    and e.executor = p_executor
    and e.kind = 'cloud'
    and e.state = 'active'
    and e.trust = 'trusted'
    and l.executor = p_executor
    and l.token = p_lease_token
    and l.expires_at > v_now;
  if not found then
    raise exception 'capture_lease_lost' using errcode = 'PT409';
  end if;

  if not atum_private.cloud_owner_serial(v_enrollment.owner) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select * into v_cmd
  from atum_private.capture_commands
  where owner = v_enrollment.owner
    and capture_id = p_capture_id
    and agent = v_enrollment.agent
  for update;
  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;

  select * into v_grant from atum_private.capture_grants where job_id = v_cmd.job_id for share;
  if v_grant.revoked_at is not null then
    raise exception 'capture_grant_revoked' using errcode = 'PT409';
  end if;
  if v_grant.expires_at <= v_now then
    raise exception 'capture_grant_expired' using errcode = 'PT409';
  end if;

  if v_cmd.state = 'cancelled' then
    raise exception 'capture_decision_closed' using errcode = 'PT409';
  end if;

  if v_cmd.state = 'dispatching' then
    if v_cmd.stop_requested_at is not null then
      raise exception 'capture_decision_closed' using errcode = 'PT409';
    end if;
    return jsonb_build_object(
      'scheduleId', v_cmd.schedule_id,
      'occurrenceAt', v_cmd.occurrence_at_ms,
      'roomId', v_cmd.room,
      'definitionDigest', v_cmd.definition_digest
    );
  end if;

  -- state = 'queued': enforce publication + 10 s window (or decided_at for confirmed/offer).
  if v_cmd.dispatch_after is null or v_now < v_cmd.dispatch_after then
    raise exception 'capture_decision_closed' using errcode = 'PT409';
  end if;

  update atum_private.capture_commands
  set state = 'dispatching',
      dispatched_at = v_now,
      updated_at = v_now
  where owner = v_cmd.owner
    and capture_id = v_cmd.capture_id
    and state = 'queued'
  returning * into v_cmd;

  if not found then
    raise exception 'capture_decision_closed' using errcode = 'PT409';
  end if;

  -- Status revision advances when the occurrence is claimed/inserted via
  -- capture_occurrence_sync_after, so clients never see 'dispatched' before claim.
  return jsonb_build_object(
    'scheduleId', v_cmd.schedule_id,
    'occurrenceAt', v_cmd.occurrence_at_ms,
    'roomId', v_cmd.room,
    'definitionDigest', v_cmd.definition_digest
  );
end $$;

create function atum.capture_worker_agent_unavailable(
  p_controller uuid,
  p_credential_digest text,
  p_executor uuid,
  p_job_id uuid,
  p_input jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_enrollment atum_private.cloud_enrollments;
  v_job atum_private.capture_jobs;
  v_grant atum_private.capture_grants;
  v_cmd atum_private.capture_commands;
  v_occ_ms bigint;
  v_agent_user_id text;
  v_skip_reason text;
  v_rev bigint;
begin
  if p_controller is null or p_executor is null or p_job_id is null
     or p_credential_digest is null or p_credential_digest !~ '^[a-f0-9]{64}$'
     or p_input is null or jsonb_typeof(p_input) is distinct from 'object' then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;
  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  if exists (
    select 1 from jsonb_object_keys(p_input) k
    where k not in ('action', 'occurrenceAt', 'agentUserId', 'skipReason')
  )
     or p_input->>'action' is distinct from 'agent_unavailable'
     or jsonb_typeof(p_input->'occurrenceAt') is distinct from 'number'
     or coalesce(p_input->>'occurrenceAt', '') !~ '^[0-9]{1,16}$'
     or jsonb_typeof(p_input->'agentUserId') is distinct from 'string'
     or p_input->>'skipReason' not in ('missed', 'stopped', 'revoked', 'access_ended', 'unfunded', 'daily_cap') then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  v_occ_ms := (p_input->>'occurrenceAt')::bigint;
  v_agent_user_id := p_input->>'agentUserId';
  v_skip_reason := p_input->>'skipReason';

  select * into v_enrollment
  from atum_private.cloud_enrollments
  where controller = p_controller
    and executor = p_executor
    and kind = 'cloud';
  if not found then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  if not atum_private.cloud_owner_serial(v_enrollment.owner) then
    raise exception 'capture_forbidden' using errcode = 'PT403';
  end if;

  select * into v_job
  from atum_private.capture_jobs
  where id = p_job_id and owner = v_enrollment.owner
  for update;
  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;

  select * into v_grant from atum_private.capture_grants where job_id = v_job.id for share;
  if v_grant.revoked_at is not null then
    raise exception 'capture_grant_revoked' using errcode = 'PT409';
  end if;

  select * into v_cmd
  from atum_private.capture_commands
  where job_id = v_job.id
    and agent = v_enrollment.agent
    and occurrence_at_ms = v_occ_ms
    and agent_user_id = v_agent_user_id
  for update;
  if not found then
    raise exception 'capture_not_found' using errcode = 'PT404';
  end if;

  if v_job.state = 'delivering' and v_job.delivery_receipt_code = 'R5' then
    return jsonb_build_object('state', 'delivering');
  end if;
  if v_job.state <> 'command' then
    raise exception 'capture_decision_closed' using errcode = 'PT409';
  end if;

  v_rev := atum_private.capture_next_revision(v_enrollment.owner);
  update atum_private.capture_jobs
  set state = 'delivering',
      delivery_route = 'inbox',
      delivery_receipt_code = 'R5',
      delivery_agent_user_id = v_cmd.agent_user_id,
      delivery_next_attempt_at = v_now,
      delivery_deadline_at = v_now + interval '24 hours',
      status_revision = v_rev,
      updated_at = v_now
  where id = v_job.id;

  return jsonb_build_object('state', 'delivering');
end $$;

create function atum.capture_sweep(p_limit integer default 100) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_untranscribed integer := 0;
  v_confirm_expired integer := 0;
  v_delivery_failed integer := 0;
  v_keys_purged integer := 0;
  v_row record;
  v_rev bigint;
begin
  if p_limit is null or p_limit not between 1 and 1000 then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  -- 1. Transcription deadline exhausted after retry → inbox_untranscribed (R4).
  for v_row in
    select id, owner
    from atum_private.capture_jobs
    where state = 'transcribing'
      and lease_expires_at <= v_now
      and attempt_count >= 2
    order by lease_expires_at asc
    limit p_limit
    for update skip locked
  loop
    v_rev := atum_private.capture_next_revision(v_row.owner);
    update atum_private.capture_jobs
    set state = 'delivering',
        delivery_route = 'inbox_untranscribed',
        delivery_receipt_code = 'R4',
        delivery_next_attempt_at = v_now,
        delivery_deadline_at = v_now + interval '24 hours',
        lease_token_digest = null,
        lease_expires_at = null,
        status_revision = v_rev,
        updated_at = v_now
    where id = v_row.id;
    v_untranscribed := v_untranscribed + 1;
  end loop;

  -- 2. Confirmation window expired (> 24 h) → Inbox (R1).
  for v_row in
    select id, owner
    from atum_private.capture_jobs
    where state = 'needs_confirmation'
      and confirmation_expires_at <= v_now
    order by confirmation_expires_at asc
    limit p_limit
    for update skip locked
  loop
    v_rev := atum_private.capture_next_revision(v_row.owner);
    update atum_private.capture_jobs
    set state = 'delivering',
        delivery_route = 'inbox',
        delivery_receipt_code = 'R1',
        candidate_agent_user_ids = null,
        confirmation_expires_at = null,
        delivery_next_attempt_at = v_now,
        delivery_deadline_at = v_now + interval '24 hours',
        status_revision = v_rev,
        updated_at = v_now
    where id = v_row.id;
    v_confirm_expired := v_confirm_expired + 1;
  end loop;

  -- 3. Drive delivery deadline exhausted (> 24 h) → failed: drive + key purge.
  for v_row in
    select id, owner
    from atum_private.capture_jobs
    where state = 'delivering'
      and delivery_deadline_at <= v_now
    order by delivery_deadline_at asc
    limit p_limit
    for update skip locked
  loop
    v_rev := atum_private.capture_next_revision(v_row.owner);
    update atum_private.capture_jobs
    set state = 'failed',
        failure_reason = 'drive',
        delivery_next_attempt_at = null,
        terminal_at = v_now,
        status_revision = v_rev,
        updated_at = v_now
    where id = v_row.id;
    perform atum_private.capture_purge_grant_key(v_row.id, v_now);
    v_delivery_failed := v_delivery_failed + 1;
  end loop;

  -- 4. Purge expired or terminal sealed key material (> 7 days, done/failed jobs,
  --    or commands whose state/occurrence is terminal: cancelled, completed,
  --    reply_published, stopped, failed, uncertain, or skipped).
  with purged as (
    select g.job_id
    from atum_private.capture_grants g
    join atum_private.capture_jobs j on j.id = g.job_id
    where g.sealed_key_material is not null
      and (
        g.expires_at <= v_now
        or g.revoked_at is not null
        or j.state in ('done', 'failed')
        or exists (
          select 1
          from atum_private.capture_commands c
          left join atum_private.cloud_occurrences o
            on (c.occurrence_id is not null and o.id = c.occurrence_id)
            or (o.agent = c.agent and o.schedule_id = c.schedule_id and o.occurrence_at_ms = c.occurrence_at_ms)
          where c.job_id = j.id
            and (
              c.state = 'cancelled'
              or (c.state = 'dispatching' and c.stop_requested_at is not null and o.id is null)
              or o.state in ('completed', 'skipped')
            )
        )
      )
    order by g.expires_at asc
    limit p_limit
    for update of g skip locked
  )
  update atum_private.capture_grants g
  set sealed_key_material = null,
      purged_at = coalesce(g.purged_at, v_now)
  from purged p
  where g.job_id = p.job_id;

  get diagnostics v_keys_purged = row_count;

  return jsonb_build_object(
    'untranscribedFallback', v_untranscribed,
    'confirmationExpired', v_confirm_expired,
    'deliveryFailed', v_delivery_failed,
    'keysPurged', v_keys_purged
  );
end $$;

-- ── 5. Explicit least-privilege grants (service_role only) ───────────────────

revoke all on function
  atum.capture_register_room(uuid, text),
  atum.capture_intake(uuid, text, jsonb, text, text),
  atum.capture_status(uuid, bigint),
  atum.capture_decide(uuid, uuid, jsonb),
  atum.capture_cancel(uuid, uuid),
  atum.capture_revoke_grant(uuid, uuid),
  atum.capture_set_aliases(uuid, text, jsonb),
  atum.capture_jev_request_digest(uuid, text, text),
  atum.capture_owner_agents_context(uuid),
  atum.capture_worker_claim(uuid, text, uuid, text, integer),
  atum.capture_worker_release_key(uuid, text, uuid, text),
  atum.capture_worker_renew_lease(uuid, text, uuid, text, integer),
  atum.capture_worker_fail_media_mismatch(uuid, text, uuid, text),
  atum.capture_worker_submit_transcript(uuid, text, uuid, text, jsonb),
  atum.capture_worker_instruction(uuid, text, uuid, uuid, uuid),
  atum.capture_route_apply(uuid, jsonb),
  atum.capture_delivery_complete(uuid, jsonb),
  atum.capture_commands_ready(uuid, text, uuid, uuid),
  atum.capture_command_record_notice(uuid, text, uuid, uuid, uuid, text),
  atum.capture_command_dispatch(uuid, text, uuid, uuid, uuid),
  atum.capture_worker_agent_unavailable(uuid, text, uuid, uuid, jsonb),
  atum.capture_sweep(integer)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;

grant execute on function
  atum.capture_register_room(uuid, text),
  atum.capture_intake(uuid, text, jsonb, text, text),
  atum.capture_status(uuid, bigint),
  atum.capture_decide(uuid, uuid, jsonb),
  atum.capture_cancel(uuid, uuid),
  atum.capture_revoke_grant(uuid, uuid),
  atum.capture_set_aliases(uuid, text, jsonb),
  atum.capture_jev_request_digest(uuid, text, text),
  atum.capture_owner_agents_context(uuid),
  atum.capture_worker_claim(uuid, text, uuid, text, integer),
  atum.capture_worker_release_key(uuid, text, uuid, text),
  atum.capture_worker_renew_lease(uuid, text, uuid, text, integer),
  atum.capture_worker_fail_media_mismatch(uuid, text, uuid, text),
  atum.capture_worker_submit_transcript(uuid, text, uuid, text, jsonb),
  atum.capture_worker_instruction(uuid, text, uuid, uuid, uuid),
  atum.capture_route_apply(uuid, jsonb),
  atum.capture_delivery_complete(uuid, jsonb),
  atum.capture_commands_ready(uuid, text, uuid, uuid),
  atum.capture_command_record_notice(uuid, text, uuid, uuid, uuid, text),
  atum.capture_command_dispatch(uuid, text, uuid, uuid, uuid),
  atum.capture_worker_agent_unavailable(uuid, text, uuid, uuid, jsonb),
  atum.capture_sweep(integer)
  to service_role;

commit;
