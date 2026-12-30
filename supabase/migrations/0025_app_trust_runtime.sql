-- R1 trust/runtime spine. Existing integrations keep their current credential
-- path until real app versions have passed conformance and are activated.
-- The resolver functions added here therefore fail closed by design and are
-- dormant until a later application-wiring phase.

create table atum.app_versions (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  version text not null
    check (char_length(trim(version)) between 1 and 100 and version !~ '[[:space:]]'),
  runtime_kind text not null check (runtime_kind in ('internal', 'remote')),
  runtime_base_url text,
  protocol_version integer not null default 0 check (protocol_version between 0 and 32767),
  manifest_digest text
    check (
      manifest_digest is null
      or (manifest_digest = lower(manifest_digest) and manifest_digest ~ '^[0-9a-f]{64}$')
    ),
  config_digest text not null
    check (config_digest = lower(config_digest) and config_digest ~ '^[0-9a-f]{64}$'),
  status text not null default 'draft' check (status in ('draft', 'approved', 'retired')),
  conformance_status text not null default 'untested'
    check (conformance_status in ('untested', 'passed', 'failed')),
  conformance_evidence_digest text
    check (
      conformance_evidence_digest is null
      or (
        conformance_evidence_digest = lower(conformance_evidence_digest)
        and conformance_evidence_digest ~ '^[0-9a-f]{64}$'
      )
    ),
  conformance_checked_at timestamptz,
  approved_at timestamptz,
  retired_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (app_id, version),
  check (
    (runtime_kind = 'internal' and runtime_base_url is null)
    or (
      runtime_kind = 'remote'
      and char_length(runtime_base_url) between 8 and 2048
      and runtime_base_url !~ '[?#@]'
      and runtime_base_url !~ '[[:space:]]'
      and (
        (
          runtime_base_url ~ '^https://'
          and runtime_base_url !~ '^https://(localhost([:/]|$)|127\.|10\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|\[)'
        )
        or runtime_base_url ~ '^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]{1,5})?(/|$)'
      )
    )
  ),
  check ((status = 'approved') = (approved_at is not null and retired_at is null)),
  check ((status = 'retired') = (retired_at is not null)),
  check (
    (conformance_status = 'untested'
      and conformance_evidence_digest is null
      and conformance_checked_at is null)
    or (
      conformance_status in ('passed', 'failed')
      and conformance_evidence_digest is not null
      and conformance_checked_at is not null
    )
  )
);

comment on column atum.app_versions.runtime_base_url is
  'URL-shape validation only. The platform HTTP client must resolve DNS and reject private, loopback, link-local, and otherwise disallowed destinations at request time.';

create index app_versions_app_status_idx
  on atum.app_versions (app_id, status, conformance_status, created_at desc);

create trigger app_versions_set_updated_at
  before update on atum.app_versions
  for each row execute function atum.set_updated_at();

alter table atum.app_versions enable row level security;
revoke all on atum.app_versions from public, anon, authenticated, service_role;
grant select, insert, update on atum.app_versions to service_role;

alter table atum.apps
  add column active_version_id uuid references atum.app_versions (id) on delete restrict,
  add column disabled_at timestamptz,
  add column disabled_reason text;

alter table atum.apps alter column status set default 'disabled';

update atum.apps
set disabled_at = coalesce(disabled_at, updated_at),
    disabled_reason = coalesce(nullif(trim(disabled_reason), ''), 'phase0_registry_state')
where status = 'disabled';

alter table atum.apps
  add constraint apps_disabled_state_check check (
    (status = 'active' and disabled_at is null and disabled_reason is null)
    or (
      status = 'disabled'
      and disabled_at is not null
      and char_length(trim(disabled_reason)) between 1 and 500
    )
  );

create table atum.app_trust_events (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  credential_id uuid references atum.app_service_credentials (id) on delete restrict,
  app_version_id uuid references atum.app_versions (id) on delete restrict,
  event_type text not null check (event_type in (
    'credential_provisioned', 'credential_rotated', 'credential_revoked',
    'app_disabled', 'app_enabled', 'version_registered',
    'version_status_changed', 'conformance_evaluated', 'version_activated'
  )),
  direction text check (direction is null or direction in ('platform_to_app', 'app_to_platform')),
  details jsonb not null default '{}'::jsonb
    check (jsonb_typeof(details) = 'object' and pg_column_size(details) <= 4096),
  occurred_at timestamptz not null default now()
);

create index app_trust_events_app_time_idx
  on atum.app_trust_events (app_id, occurred_at desc, id desc);

alter table atum.app_trust_events enable row level security;
revoke all on atum.app_trust_events from public, anon, authenticated, service_role;
grant select on atum.app_trust_events to service_role;

create function atum.guard_app_version()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    if row(new.app_id, new.version) is distinct from row(old.app_id, old.version) then
      raise exception 'app_version_identity_is_immutable' using errcode = '22023';
    end if;
    if old.status in ('approved', 'retired') and row(
      new.app_id, new.version, new.runtime_kind, new.runtime_base_url,
      new.protocol_version, new.manifest_digest, new.config_digest
    ) is distinct from row(
      old.app_id, old.version, old.runtime_kind, old.runtime_base_url,
      old.protocol_version, old.manifest_digest, old.config_digest
    ) then
      raise exception 'approved_app_version_is_immutable' using errcode = '22023';
    end if;
    if old.status = 'approved' and new.status not in ('approved', 'retired') then
      raise exception 'invalid_app_version_status_transition' using errcode = '22023';
    end if;
    if old.status = 'retired' and new.status <> 'retired' then
      raise exception 'retired_app_version_is_immutable' using errcode = '22023';
    end if;
  end if;

  if new.conformance_status = 'untested' then
    new.conformance_evidence_digest := null;
    new.conformance_checked_at := null;
  elsif tg_op = 'INSERT'
     or new.conformance_status is distinct from old.conformance_status
     or new.conformance_evidence_digest is distinct from old.conformance_evidence_digest then
    if new.conformance_evidence_digest is null then
      raise exception 'conformance_evidence_required' using errcode = '22023';
    end if;
    if tg_op = 'UPDATE'
       and new.conformance_status is distinct from old.conformance_status
       and new.conformance_evidence_digest is not distinct from old.conformance_evidence_digest then
      raise exception 'new_conformance_evidence_required' using errcode = '22023';
    end if;
    new.conformance_checked_at := now();
  end if;

  if new.status = 'approved' then
    new.approved_at := case
      when tg_op = 'UPDATE' then coalesce(old.approved_at, new.approved_at, now())
      else coalesce(new.approved_at, now())
    end;
    new.retired_at := null;
  elsif new.status = 'retired' then
    if exists (select 1 from atum.apps app where app.active_version_id = new.id) then
      raise exception 'active_app_version_cannot_be_retired' using errcode = '22023';
    end if;
    new.approved_at := case
      when tg_op = 'UPDATE' then coalesce(old.approved_at, new.approved_at)
      else new.approved_at
    end;
    new.retired_at := coalesce(new.retired_at, now());
  else
    new.approved_at := null;
    new.retired_at := null;
  end if;
  return new;
end;
$$;

create trigger app_versions_guard
  before insert or update on atum.app_versions
  for each row execute function atum.guard_app_version();

create function atum.audit_app_version()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    insert into atum.app_trust_events (app_id, app_version_id, event_type, details)
    values (
      new.app_id,
      new.id,
      'version_registered',
      jsonb_build_object(
        'version', new.version,
        'status', new.status,
        'conformance_status', new.conformance_status,
        'config_digest', new.config_digest
      )
    );
    return new;
  end if;

  if new.status is distinct from old.status then
    insert into atum.app_trust_events (app_id, app_version_id, event_type, details)
    values (
      new.app_id,
      new.id,
      'version_status_changed',
      jsonb_build_object('from', old.status, 'to', new.status)
    );
  end if;

  if new.conformance_status is distinct from old.conformance_status
     or new.conformance_evidence_digest is distinct from old.conformance_evidence_digest then
    insert into atum.app_trust_events (app_id, app_version_id, event_type, details)
    values (
      new.app_id,
      new.id,
      'conformance_evaluated',
      jsonb_build_object(
        'from', old.conformance_status,
        'to', new.conformance_status,
        'evidence_digest', new.conformance_evidence_digest
      )
    );
  end if;
  return new;
end;
$$;

create trigger app_versions_audit
  after insert or update of status, conformance_status, conformance_evidence_digest
  on atum.app_versions
  for each row execute function atum.audit_app_version();

create function atum.guard_app_trust_state()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  selected_version atum.app_versions%rowtype;
begin
  if tg_op = 'INSERT' and new.status = 'active' then
    raise exception 'new_app_must_start_disabled' using errcode = '22023';
  end if;

  if (tg_op = 'INSERT' or new.active_version_id is distinct from old.active_version_id)
     and new.active_version_id is not null then
    select * into selected_version
    from atum.app_versions version_entry
    where version_entry.id = new.active_version_id
    for share;
    if selected_version.id is null
       or selected_version.app_id <> new.id
       or selected_version.status <> 'approved'
       or selected_version.conformance_status <> 'passed' then
      raise exception 'invalid_active_app_version' using errcode = '22023';
    end if;
  end if;

  if tg_op = 'UPDATE'
     and new.status = 'active' and new.active_version_id is null
     and (old.status is distinct from new.status
       or old.active_version_id is distinct from new.active_version_id) then
    raise exception 'active_app_requires_version' using errcode = '22023';
  end if;

  if new.status = 'disabled' then
    new.disabled_at := case
      when tg_op = 'UPDATE' and old.status = 'disabled' then old.disabled_at
      else now()
    end;
    new.disabled_reason := coalesce(nullif(trim(new.disabled_reason), ''), 'operator_disabled');
  else
    new.disabled_at := null;
    new.disabled_reason := null;
  end if;
  return new;
end;
$$;

create trigger apps_guard_trust_state
  before insert or update on atum.apps
  for each row execute function atum.guard_app_trust_state();

create function atum.after_app_trust_state_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.status is distinct from old.status then
    insert into atum.app_trust_events (app_id, app_version_id, event_type, details)
    values (
      new.id,
      new.active_version_id,
      case when new.status = 'disabled' then 'app_disabled' else 'app_enabled' end,
      jsonb_build_object('reason', new.disabled_reason)
    );
  end if;

  if new.active_version_id is distinct from old.active_version_id
     and new.active_version_id is not null then
    insert into atum.app_trust_events (app_id, app_version_id, event_type)
    values (new.id, new.active_version_id, 'version_activated');
  end if;

  if new.status = 'disabled' and old.status <> 'disabled' then
    with cancelled as (
      update atum.specialist_turn_jobs job
      set status = 'failed',
          lease_token = null,
          lease_expires_at = null,
          last_error_code = 'app_disabled',
          completed_at = now(),
          updated_at = now()
      where job.app_id = new.id
        and job.status in ('pending', 'processing')
      returning job.source_message_id, job.attempts
    )
    update atum.messages message
    set metadata = jsonb_set(
      coalesce(message.metadata, '{}'::jsonb),
      '{specialist_dispatch}',
      coalesce(message.metadata -> 'specialist_dispatch', '{}'::jsonb)
        || jsonb_build_object(
          'state', 'failed',
          'attempt', cancelled.attempts,
          'error_code', 'app_disabled'
        ),
      true
    )
    from cancelled
    where message.id = cancelled.source_message_id;
  end if;
  return new;
end;
$$;

create trigger apps_after_trust_state_change
  after update of status, active_version_id on atum.apps
  for each row execute function atum.after_app_trust_state_change();

create function atum.guard_app_service_credential()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  allowed_scopes text[];
begin
  allowed_scopes := case new.direction
    when 'app_to_platform' then
      array['messages.write', 'memory.write', 'conversations.write']::text[]
    when 'platform_to_app' then array['invoke']::text[]
    else '{}'::text[]
  end;

  if not (new.scopes <@ allowed_scopes)
     or cardinality(new.scopes) <> (
       select count(distinct scope_value) from unnest(new.scopes) scope_value
     ) then
    raise exception 'invalid_app_credential_scopes' using errcode = '22023';
  end if;

  if new.revoked_at is not null and new.revoked_at > now() then
    raise exception 'app_credential_revocation_cannot_be_future' using errcode = '22023';
  end if;
  if new.last_used_at is not null and new.last_used_at > now() + interval '5 minutes' then
    raise exception 'app_credential_usage_cannot_be_future' using errcode = '22023';
  end if;

  if tg_op = 'UPDATE' then
    if row(new.app_id, new.direction, new.secret_hash, new.scopes, new.not_before, new.expires_at)
       is distinct from
       row(old.app_id, old.direction, old.secret_hash, old.scopes, old.not_before, old.expires_at) then
      raise exception 'app_credential_binding_is_immutable' using errcode = '22023';
    end if;
    if old.revoked_at is not null and new.revoked_at is distinct from old.revoked_at then
      raise exception 'revoked_app_credential_is_immutable' using errcode = '22023';
    end if;
    if old.last_used_at is not null
       and (new.last_used_at is null or new.last_used_at < old.last_used_at) then
      raise exception 'app_credential_usage_cannot_move_backward' using errcode = '22023';
    end if;
  end if;
  return new;
end;
$$;

create trigger app_service_credentials_guard
  before insert or update on atum.app_service_credentials
  for each row execute function atum.guard_app_service_credential();

do $$
begin
  if exists (
    select 1
    from atum.app_service_credentials credential
    where not (
      (credential.direction = 'app_to_platform'
        and credential.scopes <@ array[
          'messages.write', 'memory.write', 'conversations.write'
        ]::text[])
      or
      (credential.direction = 'platform_to_app'
        and credential.scopes <@ array['invoke']::text[])
    )
    or cardinality(credential.scopes) <> (
      select count(distinct scope_value) from unnest(credential.scopes) scope_value
    )
  ) then
    raise exception 'r1_invalid_existing_credential_scope';
  end if;
end;
$$;

do $$
begin
  if exists (
    select credential.secret_hash
    from atum.app_service_credentials credential
    group by credential.secret_hash
    having count(*) > 1
  ) then
    raise exception 'r1_directional_credential_secret_reuse';
  end if;
end;
$$;

-- One raw secret must never authenticate both directions (or two apps).
create unique index app_service_credentials_secret_hash_unique
  on atum.app_service_credentials (secret_hash);

create function atum.audit_app_service_credential()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  audit_event text;
begin
  if tg_op = 'INSERT' then
    audit_event := case when new.not_before <= now()
      and (new.expires_at is null or new.expires_at > now())
      and new.revoked_at is null
      and exists (
        select 1 from atum.app_service_credentials existing
        where existing.app_id = new.app_id
          and existing.direction = new.direction
          and existing.id <> new.id
          and existing.revoked_at is null
          and existing.not_before <= now()
          and (existing.expires_at is null or existing.expires_at > now())
      ) then 'credential_rotated' else 'credential_provisioned' end;
  elsif old.revoked_at is null and new.revoked_at is not null then
    audit_event := 'credential_revoked';
  else
    return new;
  end if;

  insert into atum.app_trust_events (app_id, credential_id, event_type, direction)
  values (new.app_id, new.id, audit_event, new.direction);
  return new;
end;
$$;

create trigger app_service_credentials_audit
  after insert or update of revoked_at on atum.app_service_credentials
  for each row execute function atum.audit_app_service_credential();

revoke delete, truncate on atum.app_service_credentials from service_role;

create function atum.authenticate_app_credential(
  candidate_secret_hash text,
  required_scope text
)
returns table (
  app_id uuid,
  app_slug text,
  credential_id uuid,
  app_version_id uuid,
  app_version text,
  scopes text[]
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  matched record;
begin
  if candidate_secret_hash is null
     or candidate_secret_hash !~ '^[0-9a-f]{64}$'
     or required_scope is null then
    return;
  end if;

  select
    credential.id as credential_id,
    credential.app_id,
    credential.scopes,
    credential.last_used_at,
    app.slug as app_slug,
    version_entry.id as app_version_id,
    version_entry.version as app_version
  into matched
  from atum.app_service_credentials credential
  join atum.apps app on app.id = credential.app_id
  join atum.app_versions version_entry on version_entry.id = app.active_version_id
  where credential.secret_hash = candidate_secret_hash
    and credential.direction = 'app_to_platform'
    and required_scope = any(credential.scopes)
    and credential.revoked_at is null
    and credential.not_before <= now()
    and (credential.expires_at is null or credential.expires_at > now())
    and app.status = 'active'
    and version_entry.app_id = app.id
    and version_entry.status = 'approved'
    and version_entry.conformance_status = 'passed'
  for share of app, version_entry;

  if matched.credential_id is null then return; end if;
  if matched.last_used_at is null
     or matched.last_used_at < now() - interval '60 seconds' then
    update atum.app_service_credentials credential
    set last_used_at = now()
    where credential.id = matched.credential_id
      and (credential.last_used_at is null
        or credential.last_used_at < now() - interval '60 seconds');
  end if;

  return query select
    matched.app_id,
    matched.app_slug,
    matched.credential_id,
    matched.app_version_id,
    matched.app_version,
    matched.scopes;
end;
$$;

create function atum.resolve_app_runtime(
  candidate_secret_hash text,
  expected_app_slug text,
  required_scope text
)
returns table (
  app_id uuid,
  app_slug text,
  credential_id uuid,
  app_version_id uuid,
  app_version text,
  runtime_kind text,
  runtime_base_url text,
  protocol_version integer,
  config_digest text,
  scopes text[]
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  matched_credential atum.app_service_credentials%rowtype;
  matched_app atum.apps%rowtype;
  matched_version atum.app_versions%rowtype;
begin
  if expected_app_slug is null or required_scope is null then return; end if;

  select * into matched_app
  from atum.apps app
  where app.slug = lower(trim(expected_app_slug))
    and app.status = 'active'
  for share;
  if matched_app.id is null or matched_app.active_version_id is null then return; end if;

  select * into matched_version
  from atum.app_versions version_entry
  where version_entry.id = matched_app.active_version_id
    and version_entry.app_id = matched_app.id
    and version_entry.status = 'approved'
    and version_entry.conformance_status = 'passed'
  for share;
  if matched_version.id is null then return; end if;

  if matched_version.runtime_kind = 'remote' then
    if candidate_secret_hash is null
       or candidate_secret_hash !~ '^[0-9a-f]{64}$' then
      return;
    end if;
    select * into matched_credential
    from atum.app_service_credentials credential
    where credential.secret_hash = candidate_secret_hash
      and credential.app_id = matched_app.id
      and credential.direction = 'platform_to_app'
      and required_scope = any(credential.scopes)
      and credential.revoked_at is null
      and credential.not_before <= now()
      and (credential.expires_at is null or credential.expires_at > now());
    if matched_credential.id is null then return; end if;
    if matched_credential.last_used_at is null
       or matched_credential.last_used_at < now() - interval '60 seconds' then
      update atum.app_service_credentials credential
      set last_used_at = now()
      where credential.id = matched_credential.id
        and (credential.last_used_at is null
          or credential.last_used_at < now() - interval '60 seconds');
    end if;
  elsif candidate_secret_hash is not null or required_scope <> 'invoke' then
    return;
  end if;

  return query select
    matched_app.id,
    matched_app.slug,
    matched_credential.id,
    matched_version.id,
    matched_version.version,
    matched_version.runtime_kind,
    matched_version.runtime_base_url,
    matched_version.protocol_version,
    matched_version.config_digest,
    coalesce(matched_credential.scopes, '{}'::text[]);
end;
$$;

revoke all on function atum.authenticate_app_credential(text, text)
  from public, anon, authenticated, service_role;
revoke all on function atum.resolve_app_runtime(text, text, text)
  from public, anon, authenticated, service_role;
grant execute on function atum.authenticate_app_credential(text, text) to service_role;
grant execute on function atum.resolve_app_runtime(text, text, text) to service_role;

revoke all on function atum.guard_app_version()
  from public, anon, authenticated, service_role;
revoke all on function atum.audit_app_version()
  from public, anon, authenticated, service_role;
revoke all on function atum.guard_app_trust_state()
  from public, anon, authenticated, service_role;
revoke all on function atum.after_app_trust_state_change()
  from public, anon, authenticated, service_role;
revoke all on function atum.guard_app_service_credential()
  from public, anon, authenticated, service_role;
revoke all on function atum.audit_app_service_credential()
  from public, anon, authenticated, service_role;
