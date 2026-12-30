-- R4 consent/context binding. Existing grants, access rows, handoff packets,
-- and job context snapshots remain the only canonical truths. Every new pin is
-- nullable and every evidence row begins in the explicit v0 compatibility state.

alter table atum.app_memory_grants
  add column installation_id uuid,
  add column subject_id uuid,
  add column granted_app_version_id uuid,
  add column expires_at timestamptz,
  add constraint app_memory_grants_identity_pins_together_check check (
    (installation_id is null) = (subject_id is null)
  ),
  add constraint app_memory_grants_identity_binding_fk
    foreign key (installation_id, subject_id, app_id)
    references atum.app_installations (id, subject_id, app_id) on delete restrict,
  add constraint app_memory_grants_version_binding_fk
    foreign key (granted_app_version_id, app_id)
    references atum.app_versions (id, app_id) on delete restrict,
  add constraint app_memory_grants_expiry_check check (
    expires_at is null or expires_at > granted_at
  );

alter table atum.memory_accesses
  add column target_installation_id uuid,
  add column target_subject_id uuid,
  add column target_app_version_id uuid,
  add column evidence_version smallint not null default 0
    check (evidence_version in (0, 1)),
  add column evidence_key_app_id uuid references atum.apps (id) on delete restrict,
  add column evidence_digest bytea,
  add column evidence_key_id text,
  add column evidence_recorded_at timestamptz,
  add constraint memory_accesses_identity_pins_together_check check (
    (target_installation_id is null) = (target_subject_id is null)
  ),
  add constraint memory_accesses_identity_binding_fk
    foreign key (target_installation_id, target_subject_id, target_app_id)
    references atum.app_installations (id, subject_id, app_id) on delete restrict,
  add constraint memory_accesses_version_binding_fk
    foreign key (target_app_version_id, target_app_id)
    references atum.app_versions (id, app_id) on delete restrict,
  add constraint memory_accesses_evidence_digest_check check (
    evidence_digest is null or octet_length(evidence_digest) = 32
  ),
  add constraint memory_accesses_evidence_key_id_check check (
    evidence_key_id is null or evidence_key_id ~ '^[A-Za-z0-9_.:-]{1,100}$'
  ),
  add constraint memory_accesses_evidence_shape_check check (
    (
      evidence_version = 0
      and evidence_key_app_id is null
      and evidence_digest is null
      and evidence_key_id is null
      and evidence_recorded_at is null
    ) or (
      evidence_version = 1
      and evidence_key_app_id is not null
      and evidence_digest is not null
      and evidence_key_id is not null
      and evidence_recorded_at is not null
    )
  );

alter table atum.specialist_handoff_packets
  drop constraint specialist_handoff_packets_status_check,
  add column target_installation_id uuid,
  add column target_subject_id uuid,
  add column target_app_version_id uuid,
  add column revoked_at timestamptz,
  add constraint specialist_handoff_packets_status_check check (
    status in ('pending', 'consumed', 'expired', 'revoked')
  ),
  add constraint specialist_handoff_packets_revoked_shape_check check (
    (status = 'revoked') = (revoked_at is not null)
  ),
  add constraint specialist_handoff_packets_identity_pins_together_check check (
    (target_installation_id is null) = (target_subject_id is null)
  ),
  add constraint specialist_handoff_packets_identity_binding_fk
    foreign key (target_installation_id, target_subject_id, target_app_id)
    references atum.app_installations (id, subject_id, app_id) on delete restrict,
  add constraint specialist_handoff_packets_version_binding_fk
    foreign key (target_app_version_id, target_app_id)
    references atum.app_versions (id, app_id) on delete restrict;

comment on column atum.app_memory_grants.installation_id is
  'Nullable pairwise installation that consent was captured against. Future wiring must pin every category for one user/app coherently.';
comment on column atum.app_memory_grants.subject_id is
  'Nullable pairwise subject paired with installation_id; never a platform user identifier.';
comment on column atum.app_memory_grants.granted_app_version_id is
  'Non-authorizing provenance only. App review or active-version changes do not invalidate consent.';
comment on column atum.app_memory_grants.expires_at is
  'Optional consent expiry. Effective consent requires revoked_at is null and expires_at is null or later than now(). Re-consent clears expiry.';
comment on column atum.memory_accesses.target_installation_id is
  'Historical target-installation provenance; never evaluated as a liveness fence.';
comment on column atum.memory_accesses.target_subject_id is
  'Historical target-subject provenance paired with target_installation_id.';
comment on column atum.memory_accesses.target_app_version_id is
  'Historical, non-authorizing target app-version provenance.';
comment on column atum.memory_accesses.evidence_version is
  'Externally keyed disclosure evidence shape: 0 is the pre-R4 compatibility row and 1 is complete keyed evidence.';
comment on column atum.memory_accesses.evidence_key_app_id is
  'App whose externally held audit key identified by evidence_key_id produced the disclosure digest.';
comment on column atum.memory_accesses.evidence_digest is
  'Externally produced 32-byte keyed disclosure digest; PostgreSQL stores but never computes it.';
comment on column atum.memory_accesses.evidence_key_id is
  'Non-secret external key identifier only; no key, secret, or derivation input is stored in PostgreSQL.';
comment on column atum.memory_accesses.evidence_recorded_at is
  'Server-recorded timestamp for complete v1 keyed disclosure evidence.';
comment on column atum.specialist_handoff_packets.target_installation_id is
  'Nullable target installation. A non-active pin prevents disclosure; merge lifecycle must re-point or explicitly retire live pins.';
comment on column atum.specialist_handoff_packets.target_subject_id is
  'Nullable target subject paired with target_installation_id.';
comment on column atum.specialist_handoff_packets.target_app_version_id is
  'Historical, non-authorizing target app-version provenance.';
comment on column atum.specialist_handoff_packets.revoked_at is
  'Paired timestamp for the explicit revoked packet state.';

create function atum.identity_pin_is_live(
  pinned_installation_id uuid,
  pinned_subject_id uuid,
  pinned_app_id uuid
)
returns boolean
language sql
stable
set search_path = ''
as $$
  select case
    when pinned_installation_id is null and pinned_subject_id is null then true
    when pinned_installation_id is null or pinned_subject_id is null or pinned_app_id is null then false
    else exists (
      select 1
      from atum.app_installations installation
      where installation.id = pinned_installation_id
        and installation.subject_id = pinned_subject_id
        and installation.app_id = pinned_app_id
        and installation.status = 'active'
    )
  end;
$$;

create or replace function atum.load_specialist_turn_context(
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
    'handoff', handoff,
    'memory_truncated', was_truncated
  );
end;
$$;

-- Access rows may disappear only through their existing privacy lifecycle
-- cascades. Ordinary updates cannot rewrite disclosure identity or v1 evidence.
create function atum.guard_memory_access_evidence()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if row(
    new.id, new.user_id, new.entry_id, new.source_app_id, new.target_app_id,
    new.category, new.turn_id, new.job_id, new.grant_version, new.read_at,
    new.target_installation_id, new.target_subject_id, new.target_app_version_id
  ) is distinct from row(
    old.id, old.user_id, old.entry_id, old.source_app_id, old.target_app_id,
    old.category, old.turn_id, old.job_id, old.grant_version, old.read_at,
    old.target_installation_id, old.target_subject_id, old.target_app_version_id
  ) then
    raise exception 'memory_access_provenance_is_immutable' using errcode = '22023';
  end if;

  if new is not distinct from old then return new; end if;
  if old.evidence_version = 0
     and new.evidence_version = 1
     and old.evidence_key_app_id is null
     and old.evidence_digest is null
     and old.evidence_key_id is null
     and old.evidence_recorded_at is null
     and new.evidence_key_app_id is not null
     and new.evidence_digest is not null
     and new.evidence_key_id is not null
     and new.evidence_recorded_at is not null then
    return new;
  end if;
  raise exception 'memory_access_evidence_is_immutable' using errcode = '22023';
end;
$$;

create trigger memory_accesses_guard_evidence
  before update on atum.memory_accesses
  for each row execute function atum.guard_memory_access_evidence();

create function atum.record_memory_disclosure_evidence(
  target_access_id uuid,
  key_app_id uuid,
  disclosure_digest bytea,
  disclosure_key_id text,
  recorded_at timestamptz default now()
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  access_row atum.memory_accesses%rowtype;
begin
  if target_access_id is null
     or key_app_id is null
     or disclosure_digest is null
     or disclosure_key_id is null
     or recorded_at is null then
    raise exception 'invalid_memory_disclosure_evidence' using errcode = '22023';
  end if;

  select * into access_row
  from atum.memory_accesses candidate
  where candidate.id = target_access_id
  for update;
  if access_row.id is null then return false; end if;

  if access_row.evidence_version = 1 then
    if access_row.evidence_key_app_id = key_app_id
       and access_row.evidence_digest = disclosure_digest
       and access_row.evidence_key_id = disclosure_key_id
       and access_row.evidence_recorded_at = recorded_at then
      return true;
    end if;
    raise exception 'memory_access_evidence_is_immutable' using errcode = '22023';
  end if;

  update atum.memory_accesses
  set evidence_version = 1,
      evidence_key_app_id = key_app_id,
      evidence_digest = disclosure_digest,
      evidence_key_id = disclosure_key_id,
      evidence_recorded_at = recorded_at
  where id = access_row.id and evidence_version = 0;
  return found;
end;
$$;

revoke all on function atum.guard_memory_access_evidence()
  from public, anon, authenticated, service_role;
revoke all on function atum.record_memory_disclosure_evidence(uuid, uuid, bytea, text, timestamptz)
  from public, anon, authenticated, service_role;

-- Runtime mutation remains behind the existing definer procedures.
revoke all on atum.app_memory_grants, atum.memory_accesses, atum.specialist_handoff_packets
  from service_role;
grant select on atum.app_memory_grants, atum.memory_accesses, atum.specialist_handoff_packets
  to service_role;

-- Browser/PostgREST access is an explicit owner-readable legacy-safe column
-- set. Identity and keyed-evidence provenance remain server-only.
revoke select on atum.app_memory_grants, atum.memory_accesses from authenticated;
grant select (
  user_id, app_id, category, sensitivity_ceiling, grant_version,
  granted_at, revoked_at, expires_at
) on atum.app_memory_grants to authenticated;
grant select (
  id, user_id, entry_id, source_app_id, target_app_id, category,
  turn_id, job_id, grant_version, read_at
) on atum.memory_accesses to authenticated;
revoke all on atum.specialist_handoff_packets from authenticated;

-- Upgrade-time dormancy proof: adding compatibility columns must not attribute
-- historical consent, identity, app version, packet revocation, or evidence.
do $$
begin
  if exists (
    select 1 from atum.app_memory_grants
    where installation_id is not null or subject_id is not null
      or granted_app_version_id is not null or expires_at is not null
  ) then raise exception 'r4_grant_bindings_must_remain_unpopulated'; end if;
  if exists (
    select 1 from atum.memory_accesses
    where target_installation_id is not null or target_subject_id is not null
      or target_app_version_id is not null or evidence_version <> 0
      or evidence_key_app_id is not null or evidence_digest is not null
      or evidence_key_id is not null or evidence_recorded_at is not null
  ) then raise exception 'r4_access_bindings_must_remain_unpopulated'; end if;
  if exists (
    select 1 from atum.specialist_handoff_packets
    where target_installation_id is not null or target_subject_id is not null
      or target_app_version_id is not null or revoked_at is not null
      or status = 'revoked'
  ) then raise exception 'r4_packet_bindings_must_remain_unpopulated'; end if;
  if exists (
    select 1 from atum.specialist_turn_jobs
    where identity_installation_id is not null or identity_subject_id is not null
  ) then raise exception 'r4_job_identity_pins_must_remain_unpopulated'; end if;
end;
$$;

revoke all on function atum.identity_pin_is_live(uuid, uuid, uuid)
  from public, anon, authenticated, service_role;

-- Re-consent is authoritative: any successful grant call clears a previously
-- scheduled expiry while preserving identity/version provenance on the mutable row.
create or replace function atum.set_app_memory_grant(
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
    user_id, app_id, category, sensitivity_ceiling, grant_version, granted_at, revoked_at, expires_at
  ) values (
    owner_id, resolved_app_id, category_value, ceiling_value, 1, now(), null, null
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
      revoked_at = null,
      expires_at = null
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

-- Replace only the owner-only core. The six-argument public wrapper and its
-- resource validation, signature, and grant remain unchanged.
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
      if exists (
        select 1 from atum.memory_entries memory
        join atum.app_memory_grants grant_entry
          on grant_entry.user_id = memory.user_id
          and grant_entry.app_id = job.app_id
          and grant_entry.category = memory.category
        where memory.id = (memory_item ->> 'entry_id')::uuid
          and memory.user_id = job.user_id
          and grant_entry.grant_version = (memory_item ->> 'grant_version')::integer
          and grant_entry.expires_at is not null
          and grant_entry.expires_at <= now()
      ) then
        cancellation_code := 'memory_grant_expired';
        exit;
      end if;
      if exists (
        select 1 from atum.memory_entries memory
        join atum.app_memory_grants grant_entry
          on grant_entry.user_id = memory.user_id
          and grant_entry.app_id = job.app_id
          and grant_entry.category = memory.category
        where memory.id = (memory_item ->> 'entry_id')::uuid
          and memory.user_id = job.user_id
          and grant_entry.grant_version = (memory_item ->> 'grant_version')::integer
          and not atum.identity_pin_is_live(
            grant_entry.installation_id, grant_entry.subject_id, grant_entry.app_id
          )
      ) then
        cancellation_code := 'identity_pin_not_live';
        exit;
      end if;
    end loop;
  end if;

  packet_id := nullif(job.context_snapshot ->> 'handoff_packet_id', '')::uuid;
  if cancellation_code is null and packet_id is not null and not exists (
    select 1 from atum.specialist_handoff_packets packet
    where packet.id = packet_id and packet.status = 'pending'
      and packet.revoked_at is null
      and packet.claimed_turn_id = job.source_message_id
      and (packet.expires_at is null or packet.expires_at > now())
  ) then
    cancellation_code := 'handoff_revoked';
  end if;
  if cancellation_code is null and packet_id is not null and exists (
    select 1 from atum.specialist_handoff_packets packet
    where packet.id = packet_id and packet.status = 'pending'
      and packet.claimed_turn_id = job.source_message_id
      and (packet.expires_at is null or packet.expires_at > now())
      and not atum.identity_pin_is_live(
        packet.target_installation_id, packet.target_subject_id, packet.target_app_id
      )
  ) then
    cancellation_code := 'identity_pin_not_live';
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
