-- R3 pairwise identity delta. The schema is deliberately dormant: no identity
-- row or bridge window is seeded, and no mutation RPC is executable by the
-- runtime service role until the separately allocated membership fence lands.

create table atum.app_subjects (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  user_id uuid references auth.users (id) on delete restrict,
  subject_token text not null unique
    check (subject_token ~ '^ps_[A-Za-z0-9_-]{43}$'),
  status text not null default 'active'
    check (status in ('active', 'merged_alias', 'deleted')),
  is_primary boolean not null default true,
  superseded_by_subject_id uuid,
  created_at timestamptz not null default now(),
  merged_at timestamptz,
  deleted_at timestamptz,
  unique (id, app_id),
  unique (id, app_id, user_id),
  check (superseded_by_subject_id is null or superseded_by_subject_id <> id),
  check (
    (status = 'active' and user_id is not null and is_primary
      and superseded_by_subject_id is null and merged_at is null and deleted_at is null)
    or (status = 'merged_alias' and user_id is not null and not is_primary
      and superseded_by_subject_id is not null and merged_at is not null and deleted_at is null)
    or (status = 'deleted' and user_id is null and not is_primary
      and deleted_at is not null)
  ),
  constraint app_subjects_superseded_same_app_fk
    foreign key (superseded_by_subject_id, app_id)
    references atum.app_subjects (id, app_id) on delete restrict
    deferrable initially immediate
);

create unique index app_subjects_primary_user_app_key
  on atum.app_subjects (app_id, user_id)
  where status = 'active' and is_primary and user_id is not null;

create index app_subjects_user_status_idx
  on atum.app_subjects (user_id, status, app_id)
  where user_id is not null;

create table atum.app_installations (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  user_id uuid references auth.users (id) on delete restrict,
  subject_id uuid not null unique,
  status text not null default 'active'
    check (status in ('active', 'revoked', 'merged', 'deleted')),
  merged_into_installation_id uuid,
  installed_at timestamptz not null default now(),
  activated_at timestamptz not null default now(),
  revoked_at timestamptz,
  merged_at timestamptz,
  deleted_at timestamptz,
  updated_at timestamptz not null default now(),
  unique (id, app_id),
  unique (id, subject_id, app_id),
  check (merged_into_installation_id is null or merged_into_installation_id <> id),
  check (
    (status = 'active' and user_id is not null and merged_into_installation_id is null
      and revoked_at is null and merged_at is null and deleted_at is null)
    or (status = 'revoked' and user_id is not null and merged_into_installation_id is null
      and revoked_at is not null and merged_at is null and deleted_at is null)
    or (status = 'merged' and user_id is not null and merged_into_installation_id is not null
      and merged_at is not null and deleted_at is null)
    or (status = 'deleted' and user_id is null and deleted_at is not null)
  ),
  constraint app_installations_subject_binding_fk
    foreign key (subject_id, app_id, user_id)
    references atum.app_subjects (id, app_id, user_id) on delete restrict
    deferrable initially immediate,
  constraint app_installations_merged_same_app_fk
    foreign key (merged_into_installation_id, app_id)
    references atum.app_installations (id, app_id) on delete restrict
    deferrable initially immediate
);

create unique index app_installations_live_user_app_key
  on atum.app_installations (app_id, user_id)
  where status in ('active', 'revoked') and user_id is not null;

create index app_installations_user_status_idx
  on atum.app_installations (user_id, status, app_id)
  where user_id is not null;

create trigger app_installations_set_updated_at
  before update on atum.app_installations
  for each row execute function atum.set_updated_at();

create table atum.app_account_links (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  installation_id uuid not null,
  subject_id uuid not null,
  established_app_version_id uuid,
  external_account_ref text not null
    check (external_account_ref ~ '^[A-Za-z0-9_-]{43}$'),
  link_origin text not null check (link_origin in ('explicit', 'grandfathered')),
  authority_state text not null default 'provisional'
    check (authority_state in ('provisional', 'active', 'unlinked', 'merged', 'deleted')),
  superseded_by_link_id uuid,
  linked_at timestamptz,
  unlinked_at timestamptz,
  merged_at timestamptz,
  deleted_at timestamptz,
  created_at timestamptz not null default now(),
  unique (id, app_id),
  check (superseded_by_link_id is null or superseded_by_link_id <> id),
  check (
    (authority_state = 'provisional' and link_origin = 'grandfathered'
      and established_app_version_id is null and linked_at is null
      and unlinked_at is null and merged_at is null and deleted_at is null)
    or (authority_state = 'active' and established_app_version_id is not null
      and linked_at is not null and unlinked_at is null and merged_at is null and deleted_at is null)
    or (authority_state = 'unlinked'
      and (linked_at is not null or link_origin = 'grandfathered')
      and unlinked_at is not null
      and merged_at is null and deleted_at is null)
    or (authority_state = 'merged' and linked_at is not null and merged_at is not null
      and superseded_by_link_id is not null and deleted_at is null)
    or (authority_state = 'deleted' and deleted_at is not null)
  ),
  constraint app_account_links_installation_binding_fk
    foreign key (installation_id, subject_id, app_id)
    references atum.app_installations (id, subject_id, app_id) on delete restrict,
  constraint app_account_links_version_binding_fk
    foreign key (established_app_version_id, app_id)
    references atum.app_versions (id, app_id) on delete restrict,
  constraint app_account_links_superseded_same_app_fk
    foreign key (superseded_by_link_id, app_id)
    references atum.app_account_links (id, app_id) on delete restrict
    deferrable initially immediate
);

create unique index app_account_links_authoritative_installation_key
  on atum.app_account_links (installation_id)
  where authority_state in ('provisional', 'active');

create unique index app_account_links_authoritative_external_ref_key
  on atum.app_account_links (app_id, external_account_ref)
  where authority_state in ('provisional', 'active');

create index app_account_links_app_state_idx
  on atum.app_account_links (app_id, authority_state, created_at, id);

create table atum.app_identity_bridge_windows (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  bridge_kind text not null default 'exact_shared_uuid'
    check (bridge_kind = 'exact_shared_uuid'),
  status text not null default 'open' check (status in ('open', 'closed')),
  opened_at timestamptz not null default now(),
  closes_at timestamptz not null,
  closed_at timestamptz,
  close_reason text,
  created_at timestamptz not null default now(),
  unique (app_id, bridge_kind),
  unique (id, app_id),
  check (closes_at > opened_at),
  check (
    (status = 'open' and closed_at is null and close_reason is null)
    or (status = 'closed' and closed_at is not null and close_reason is not null
      and char_length(trim(close_reason)) between 1 and 500)
  )
);

create table atum.app_identity_events (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  app_version_id uuid,
  user_id uuid references auth.users (id) on delete set null,
  installation_id uuid,
  subject_id uuid,
  link_id uuid,
  event_type text not null check (event_type in (
    'subject_created', 'installation_created', 'installation_reactivated',
    'installation_revoked', 'link_created', 'link_activated', 'link_unlinked',
    'subject_reassigned', 'subject_merged', 'subject_deleted',
    'bridge_opened', 'bridge_closed', 'grandfather_link_created'
  )),
  idempotency_key text not null
    check (char_length(idempotency_key) between 1 and 200),
  details jsonb not null default '{}'::jsonb
    check (jsonb_typeof(details) = 'object' and pg_column_size(details) <= 4096),
  occurred_at timestamptz not null default now(),
  constraint app_identity_events_version_binding_fk
    foreign key (app_version_id, app_id)
    references atum.app_versions (id, app_id) on delete restrict,
  constraint app_identity_events_installation_binding_fk
    foreign key (installation_id, app_id)
    references atum.app_installations (id, app_id) on delete restrict,
  constraint app_identity_events_subject_binding_fk
    foreign key (subject_id, app_id)
    references atum.app_subjects (id, app_id) on delete restrict,
  constraint app_identity_events_link_binding_fk
    foreign key (link_id, app_id)
    references atum.app_account_links (id, app_id) on delete restrict,
  unique (app_id, idempotency_key)
);

create index app_identity_events_app_time_idx
  on atum.app_identity_events (app_id, occurred_at desc, id desc);

create index app_identity_events_lifecycle_obligation_idx
  on atum.app_identity_events (occurred_at, id)
  where event_type in (
    'installation_revoked', 'link_unlinked', 'subject_merged', 'subject_deleted'
  );

alter table atum.app_subjects enable row level security;
alter table atum.app_installations enable row level security;
alter table atum.app_account_links enable row level security;
alter table atum.app_identity_bridge_windows enable row level security;
alter table atum.app_identity_events enable row level security;

revoke all on atum.app_subjects from public, anon, authenticated, service_role;
revoke all on atum.app_installations from public, anon, authenticated, service_role;
revoke all on atum.app_account_links from public, anon, authenticated, service_role;
revoke all on atum.app_identity_bridge_windows from public, anon, authenticated, service_role;
revoke all on atum.app_identity_events from public, anon, authenticated, service_role;

create function atum.new_pairwise_subject_token()
returns text
language sql
volatile
set search_path = ''
as $$
  with generated as (
    select
      replace(pg_catalog.gen_random_uuid()::text, '-', '') as first_uuid,
      replace(pg_catalog.gen_random_uuid()::text, '-', '') as second_uuid,
      replace(pg_catalog.gen_random_uuid()::text, '-', '') as third_uuid
  ), entropy as (
    select
      substr(first_uuid, 1, 12) || substr(first_uuid, 14, 3) || substr(first_uuid, 18, 15)
      || substr(second_uuid, 1, 12) || substr(second_uuid, 14, 3) || substr(second_uuid, 18, 15)
      || substr(third_uuid, 1, 12) || substr(third_uuid, 14, 3) || substr(third_uuid, 18, 15)
      as random_hex
    from generated
  )
  select 'ps_' || rtrim(
    translate(encode(decode(substr(random_hex, 1, 64), 'hex'), 'base64'), '+/', '-_'),
    '='
  )
  from entropy;
$$;

create function atum.guard_app_subject()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    if row(new.id, new.app_id, new.subject_token, new.created_at)
       is distinct from row(old.id, old.app_id, old.subject_token, old.created_at) then
      raise exception 'app_subject_identity_is_immutable' using errcode = '22023';
    end if;
    if old.status = 'deleted' and new is distinct from old then
      raise exception 'deleted_app_subject_is_immutable' using errcode = '22023';
    end if;
    if old.status = 'merged_alias' and new.status not in ('merged_alias', 'deleted') then
      raise exception 'merged_app_subject_cannot_reactivate' using errcode = '22023';
    end if;
  end if;
  return new;
end;
$$;

create function atum.guard_app_installation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    if row(new.id, new.app_id, new.subject_id, new.installed_at)
       is distinct from row(old.id, old.app_id, old.subject_id, old.installed_at) then
      raise exception 'app_installation_identity_is_immutable' using errcode = '22023';
    end if;
    if old.status = 'deleted' and new is distinct from old then
      raise exception 'terminal_app_installation_is_immutable' using errcode = '22023';
    end if;
    if old.status = 'merged' and new.status <> 'deleted' then
      raise exception 'merged_app_installation_cannot_reactivate' using errcode = '22023';
    end if;
  end if;
  return new;
end;
$$;

create function atum.guard_app_account_link()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  selected_version atum.app_versions%rowtype;
begin
  if tg_op = 'UPDATE' then
    if row(new.id, new.app_id, new.installation_id, new.subject_id,
           new.external_account_ref, new.link_origin, new.created_at)
       is distinct from row(old.id, old.app_id, old.installation_id, old.subject_id,
           old.external_account_ref, old.link_origin, old.created_at) then
      raise exception 'app_account_link_identity_is_immutable' using errcode = '22023';
    end if;
    if old.established_app_version_id is not null
       and new.established_app_version_id is distinct from old.established_app_version_id then
      raise exception 'app_account_link_version_is_immutable' using errcode = '22023';
    end if;
    if old.authority_state in ('merged', 'deleted') and new is distinct from old then
      raise exception 'terminal_app_account_link_is_immutable' using errcode = '22023';
    end if;
  end if;

  if new.established_app_version_id is not null
     and (tg_op = 'INSERT'
       or new.established_app_version_id is distinct from old.established_app_version_id) then
    select * into selected_version
    from atum.app_versions version_entry
    where version_entry.id = new.established_app_version_id
      and version_entry.app_id = new.app_id
      and version_entry.status = 'approved'
      and version_entry.conformance_status = 'passed'
    for share of version_entry;
    if selected_version.id is null then
      raise exception 'invalid_link_app_version' using errcode = '22023';
    end if;
  end if;
  return new;
end;
$$;

create function atum.guard_app_identity_bridge_window()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    if row(new.id, new.app_id, new.bridge_kind, new.opened_at, new.closes_at, new.created_at)
       is distinct from row(old.id, old.app_id, old.bridge_kind, old.opened_at, old.closes_at, old.created_at) then
      raise exception 'identity_bridge_window_is_immutable' using errcode = '22023';
    end if;
    if old.status = 'closed' and new is distinct from old then
      raise exception 'closed_identity_bridge_window_is_immutable' using errcode = '22023';
    end if;
  end if;
  return new;
end;
$$;

create function atum.guard_app_identity_event()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'app_identity_events_are_append_only' using errcode = '22023';
  end if;
  -- auth.users ON DELETE SET NULL is the sole permitted redaction. The event's
  -- app, object bindings, type, idempotency key, details, and time stay fixed.
  if tg_op = 'UPDATE'
     and old.user_id is not null
     and new.user_id is null
     and row(new.id, new.app_id, new.app_version_id, new.installation_id,
             new.subject_id, new.link_id, new.event_type, new.idempotency_key,
             new.details, new.occurred_at)
         is not distinct from
         row(old.id, old.app_id, old.app_version_id, old.installation_id,
             old.subject_id, old.link_id, old.event_type, old.idempotency_key,
             old.details, old.occurred_at) then
    return new;
  end if;
  raise exception 'app_identity_events_are_append_only' using errcode = '22023';
end;
$$;

create trigger app_subjects_guard
  before update on atum.app_subjects
  for each row execute function atum.guard_app_subject();
create trigger app_installations_guard
  before update on atum.app_installations
  for each row execute function atum.guard_app_installation();
create trigger app_account_links_guard
  before insert or update on atum.app_account_links
  for each row execute function atum.guard_app_account_link();
create trigger app_identity_bridge_windows_guard
  before update on atum.app_identity_bridge_windows
  for each row execute function atum.guard_app_identity_bridge_window();
create trigger app_identity_events_guard
  before update or delete on atum.app_identity_events
  for each row execute function atum.guard_app_identity_event();

create function atum.record_app_identity_event(
  target_app_id uuid,
  target_app_version_id uuid,
  target_user_id uuid,
  target_installation_id uuid,
  target_subject_id uuid,
  target_link_id uuid,
  target_event_type text,
  stable_idempotency_key text,
  event_details jsonb default '{}'::jsonb
)
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  existing atum.app_identity_events%rowtype;
  created_id uuid;
begin
  if stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 200
     or jsonb_typeof(coalesce(event_details, '{}'::jsonb)) <> 'object'
     or pg_column_size(coalesce(event_details, '{}'::jsonb)) > 4096 then
    raise exception 'invalid_identity_event' using errcode = '22023';
  end if;
  insert into atum.app_identity_events (
    app_id, app_version_id, user_id, installation_id, subject_id, link_id,
    event_type, idempotency_key, details
  ) values (
    target_app_id, target_app_version_id, target_user_id, target_installation_id,
    target_subject_id, target_link_id, target_event_type,
    stable_idempotency_key, coalesce(event_details, '{}'::jsonb)
  ) on conflict (app_id, idempotency_key) do nothing
  returning id into created_id;
  if created_id is not null then return created_id; end if;

  select * into existing from atum.app_identity_events event
  where event.app_id = target_app_id
    and event.idempotency_key = stable_idempotency_key;
  if row(existing.app_version_id, existing.user_id, existing.installation_id,
         existing.subject_id, existing.link_id, existing.event_type, existing.details)
     is distinct from row(target_app_version_id, target_user_id, target_installation_id,
         target_subject_id, target_link_id, target_event_type,
         coalesce(event_details, '{}'::jsonb)) then
    raise exception 'identity_event_idempotency_collision' using errcode = '23505';
  end if;
  return existing.id;
end;
$$;

create function atum.resolve_or_create_app_installation(
  target_app_id uuid,
  target_user_id uuid
)
returns table (
  installation_id uuid,
  app_subject_id uuid,
  subject_token text,
  installation_status text
)
language plpgsql
set search_path = ''
as $$
declare
  target_subject atum.app_subjects%rowtype;
  target_installation atum.app_installations%rowtype;
begin
  if target_app_id is null or target_user_id is null then return; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || target_user_id::text, 0
  ));
  if not exists (
    select 1 from atum.apps app
    where app.id = target_app_id and app.status = 'active'
    for share of app
  ) or not exists (
    select 1 from auth.users account where account.id = target_user_id
  ) then return; end if;

  select * into target_subject
  from atum.app_subjects subject
  where subject.app_id = target_app_id and subject.user_id = target_user_id
    and subject.status = 'active' and subject.is_primary
  for update;

  if target_subject.id is null then
    insert into atum.app_subjects (app_id, user_id, subject_token)
    values (target_app_id, target_user_id, atum.new_pairwise_subject_token())
    returning * into target_subject;
    perform atum.record_app_identity_event(
      target_app_id, null, target_user_id, null, target_subject.id, null,
      'subject_created', 'subject-created:' || target_subject.id::text, '{}'::jsonb
    );
  end if;

  select * into target_installation
  from atum.app_installations installation
  where installation.subject_id = target_subject.id
    and installation.status in ('active', 'revoked')
  for update;

  if target_installation.id is null then
    insert into atum.app_installations (app_id, user_id, subject_id)
    values (target_app_id, target_user_id, target_subject.id)
    returning * into target_installation;
    perform atum.record_app_identity_event(
      target_app_id, null, target_user_id, target_installation.id,
      target_subject.id, null, 'installation_created',
      'installation-created:' || target_installation.id::text, '{}'::jsonb
    );
  elsif target_installation.status = 'revoked' then
    update atum.app_installations installation
    set status = 'active', activated_at = clock_timestamp(), revoked_at = null
    where installation.id = target_installation.id
    returning * into target_installation;
    perform atum.record_app_identity_event(
      target_app_id, null, target_user_id, target_installation.id,
      target_subject.id, null, 'installation_reactivated',
      'installation-reactivated:' || target_installation.id::text || ':'
        || extract(epoch from target_installation.activated_at)::text,
      '{}'::jsonb
    );
  end if;

  return query select target_installation.id, target_subject.id,
    target_subject.subject_token, target_installation.status;
end;
$$;

create function atum.establish_app_account_link(
  target_app_id uuid,
  target_user_id uuid,
  target_installation_id uuid,
  expected_subject_token text,
  expected_app_version_id uuid,
  candidate_external_account_ref text,
  stable_idempotency_key text
)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  installation atum.app_installations%rowtype;
  subject atum.app_subjects%rowtype;
  existing atum.app_account_links%rowtype;
  linked atum.app_account_links%rowtype;
  replay_event atum.app_identity_events%rowtype;
  link_event_type text;
begin
  if target_app_id is null or target_user_id is null
     or target_installation_id is null or expected_subject_token is null
     or expected_app_version_id is null or candidate_external_account_ref is null
     or candidate_external_account_ref !~ '^[A-Za-z0-9_-]{43}$'
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 200 then
    raise exception 'invalid_external_account_ref' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || target_user_id::text, 0
  ));
  if not exists (
    select 1 from atum.apps app
    where app.id = target_app_id and app.status = 'active'
    for share of app
  ) then raise exception 'link_app_is_not_active' using errcode = '55000'; end if;
  select * into installation from atum.app_installations candidate
  where candidate.id = target_installation_id and candidate.app_id = target_app_id
    and candidate.user_id = target_user_id and candidate.status = 'active'
  for update;
  select * into subject from atum.app_subjects candidate
  where candidate.id = installation.subject_id and candidate.app_id = target_app_id
    and candidate.user_id = target_user_id and candidate.status = 'active'
    and candidate.is_primary and candidate.subject_token = expected_subject_token
  for update;
  if installation.id is null or subject.id is null then
    raise exception 'link_identity_unavailable' using errcode = '55000';
  end if;
  if not exists (
    select 1 from atum.app_versions version_entry
    where version_entry.id = expected_app_version_id
      and version_entry.app_id = target_app_id
      and version_entry.status = 'approved'
      and version_entry.conformance_status = 'passed'
    for share of version_entry
  ) then raise exception 'invalid_link_app_version' using errcode = '22023'; end if;

  select * into existing from atum.app_account_links candidate
  where candidate.app_id = target_app_id
    and candidate.external_account_ref = candidate_external_account_ref
    and candidate.authority_state in ('provisional', 'active')
  for update;
  if existing.id is not null and existing.installation_id <> installation.id then
    raise exception 'external_account_already_linked' using errcode = '23505';
  end if;
  if existing.id is null then
    select * into existing from atum.app_account_links candidate
    where candidate.installation_id = installation.id
      and candidate.authority_state in ('provisional', 'active')
    for update;
    if existing.id is not null
       and existing.external_account_ref <> candidate_external_account_ref then
      raise exception 'installation_link_conflict' using errcode = '23505';
    end if;
  end if;

  select * into replay_event
  from atum.app_identity_events event
  where event.app_id = target_app_id
    and event.idempotency_key = stable_idempotency_key;
  if replay_event.id is not null then
    if existing.id is null
       or existing.authority_state <> 'active'
       or row(replay_event.app_id, replay_event.app_version_id, replay_event.user_id,
              replay_event.installation_id, replay_event.subject_id, replay_event.link_id)
          is distinct from row(target_app_id, expected_app_version_id, target_user_id,
              installation.id, subject.id, existing.id)
       or replay_event.event_type not in ('link_created', 'link_activated') then
      raise exception 'identity_event_idempotency_collision' using errcode = '23505';
    end if;
    return jsonb_build_object(
      'link_id', existing.id, 'installation_id', installation.id,
      'subject', subject.subject_token, 'authority_state', existing.authority_state
    );
  end if;

  if existing.id is null then
    insert into atum.app_account_links (
      app_id, installation_id, subject_id, established_app_version_id,
      external_account_ref, link_origin, authority_state, linked_at
    ) values (
      target_app_id, installation.id, subject.id, expected_app_version_id,
      candidate_external_account_ref, 'explicit', 'active', now()
    ) returning * into linked;
    link_event_type := 'link_created';
  elsif existing.authority_state = 'active' then
    linked := existing;
    link_event_type := 'link_activated';
  elsif existing.authority_state = 'provisional' then
    update atum.app_account_links candidate
    set established_app_version_id = expected_app_version_id,
        authority_state = 'active', linked_at = coalesce(candidate.linked_at, now()),
        unlinked_at = null
    where candidate.id = existing.id
    returning * into linked;
    link_event_type := 'link_activated';
  else
    raise exception 'app_account_link_is_terminal' using errcode = '55000';
  end if;

  perform atum.record_app_identity_event(
    target_app_id, expected_app_version_id, target_user_id, installation.id,
    subject.id, linked.id,
    link_event_type,
    stable_idempotency_key,
    jsonb_build_object('authority_state', linked.authority_state)
  );
  return jsonb_build_object(
    'link_id', linked.id, 'installation_id', installation.id,
    'subject', subject.subject_token, 'authority_state', linked.authority_state
  );
end;
$$;

create function atum.open_app_identity_bridge_window(
  target_app_id uuid,
  requested_closes_at timestamptz,
  stable_idempotency_key text
)
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  existing atum.app_identity_bridge_windows%rowtype;
  created atum.app_identity_bridge_windows%rowtype;
begin
  if target_app_id is null or requested_closes_at is null
     or requested_closes_at <= now()
     or requested_closes_at > now() + interval '90 days'
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 200 then
    raise exception 'invalid_identity_bridge_window' using errcode = '22023';
  end if;
  if not exists (
    select 1 from atum.apps app
    where app.id = target_app_id and app.status = 'active'
    for share of app
  ) then
    raise exception 'identity_bridge_app_is_not_active' using errcode = '55000';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.identity-bridge:' || target_app_id::text, 0
  ));
  select * into existing from atum.app_identity_bridge_windows bridge_window
  where bridge_window.app_id = target_app_id
    and bridge_window.bridge_kind = 'exact_shared_uuid'
  for update;
  if existing.id is not null then
    if existing.status = 'closed' then
      raise exception 'identity_bridge_window_is_closed' using errcode = '23505';
    end if;
    if existing.closes_at is distinct from requested_closes_at then
      raise exception 'identity_bridge_window_already_recorded' using errcode = '23505';
    end if;
    return existing.id;
  end if;
  insert into atum.app_identity_bridge_windows (app_id, closes_at)
  values (target_app_id, requested_closes_at)
  returning * into created;
  perform atum.record_app_identity_event(
    target_app_id, null, null, null, null, null, 'bridge_opened',
    stable_idempotency_key,
    jsonb_build_object('bridge_window_id', created.id, 'closes_at', created.closes_at)
  );
  return created.id;
end;
$$;

create function atum.close_app_identity_bridge_window(
  target_app_id uuid,
  reason_code text,
  stable_idempotency_key text
)
returns boolean
language plpgsql
set search_path = ''
as $$
declare
  target_window atum.app_identity_bridge_windows%rowtype;
begin
  if target_app_id is null or reason_code is null
     or char_length(trim(reason_code)) not between 1 and 500
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 200 then
    raise exception 'invalid_identity_bridge_close_reason' using errcode = '22023';
  end if;
  select * into target_window from atum.app_identity_bridge_windows bridge_window
  where bridge_window.app_id = target_app_id
    and bridge_window.bridge_kind = 'exact_shared_uuid'
  for update;
  if target_window.id is null then return false; end if;
  if target_window.status = 'closed' then return true; end if;
  update atum.app_identity_bridge_windows bridge_window
  set status = 'closed', closed_at = now(), close_reason = trim(reason_code)
  where bridge_window.id = target_window.id;
  perform atum.record_app_identity_event(
    target_app_id, null, null, null, null, null, 'bridge_closed',
    stable_idempotency_key,
    jsonb_build_object('bridge_window_id', target_window.id, 'reason', trim(reason_code))
  );
  return true;
end;
$$;

create function atum.grandfather_app_account_link(
  target_app_id uuid,
  target_user_id uuid,
  candidate_external_account_ref text,
  stable_idempotency_key text
)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  target_window atum.app_identity_bridge_windows%rowtype;
  identity record;
  existing atum.app_account_links%rowtype;
  installation_link atum.app_account_links%rowtype;
  created atum.app_account_links%rowtype;
begin
  if target_app_id is null or target_user_id is null
     or candidate_external_account_ref is null
     or candidate_external_account_ref !~ '^[A-Za-z0-9_-]{43}$'
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 200 then
    raise exception 'invalid_external_account_ref' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || target_user_id::text, 0
  ));
  if not exists (
    select 1 from atum.apps app
    where app.id = target_app_id and app.status = 'active'
    for share of app
  ) then
    raise exception 'identity_bridge_app_is_not_active' using errcode = '55000';
  end if;
  select * into target_window from atum.app_identity_bridge_windows bridge_window
  where bridge_window.app_id = target_app_id
    and bridge_window.bridge_kind = 'exact_shared_uuid'
    and bridge_window.status = 'open' and bridge_window.closes_at > now()
  for share;
  if target_window.id is null then
    raise exception 'identity_bridge_is_closed' using errcode = '55000';
  end if;
  select installation.id as installation_id,
         subject.id as app_subject_id,
         subject.subject_token
  into identity
  from atum.app_installations installation
  join atum.app_subjects subject
    on subject.id = installation.subject_id and subject.app_id = installation.app_id
  where installation.app_id = target_app_id
    and installation.user_id = target_user_id
    and installation.status = 'active'
    and subject.user_id = target_user_id
    and subject.status = 'active' and subject.is_primary
  for update of installation, subject;
  if identity.installation_id is null then
    raise exception 'bridge_identity_unavailable' using errcode = '55000';
  end if;
  select * into existing from atum.app_account_links candidate
  where candidate.app_id = target_app_id
    and candidate.external_account_ref = candidate_external_account_ref
    and candidate.authority_state in ('provisional', 'active')
  for update;
  if existing.id is not null then
    if existing.installation_id <> identity.installation_id
       or existing.link_origin <> 'grandfathered' then
      raise exception 'external_account_already_linked' using errcode = '23505';
    end if;
    return jsonb_build_object(
      'link_id', existing.id, 'installation_id', existing.installation_id,
      'subject', identity.subject_token, 'authority_state', existing.authority_state
    );
  end if;
  select * into installation_link from atum.app_account_links candidate
  where candidate.installation_id = identity.installation_id
    and candidate.authority_state in ('provisional', 'active')
  for update;
  if installation_link.id is not null then
    raise exception 'installation_link_conflict' using errcode = '23505';
  end if;
  insert into atum.app_account_links (
    app_id, installation_id, subject_id, external_account_ref,
    link_origin, authority_state
  ) values (
    target_app_id, identity.installation_id, identity.app_subject_id,
    candidate_external_account_ref, 'grandfathered', 'provisional'
  ) returning * into created;
  perform atum.record_app_identity_event(
    target_app_id, null, target_user_id, identity.installation_id,
    identity.app_subject_id, created.id, 'grandfather_link_created',
    stable_idempotency_key,
    jsonb_build_object('bridge_window_id', target_window.id, 'authority_state', 'provisional')
  );
  return jsonb_build_object(
    'link_id', created.id, 'installation_id', created.installation_id,
    'subject', identity.subject_token, 'authority_state', created.authority_state
  );
end;
$$;

create function atum.unlink_app_account(
  target_app_id uuid,
  target_user_id uuid,
  reason_code text,
  stable_idempotency_key text
)
returns boolean
language plpgsql
set search_path = ''
as $$
declare
  target_link atum.app_account_links%rowtype;
  target_installation atum.app_installations%rowtype;
begin
  if target_app_id is null or target_user_id is null or reason_code is null
     or char_length(trim(reason_code)) not between 1 and 500
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 200 then
    raise exception 'invalid_unlink_reason' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || target_user_id::text, 0
  ));
  select installation.* into target_installation
  from atum.app_installations installation
  where installation.app_id = target_app_id and installation.user_id = target_user_id
    and installation.status in ('active', 'revoked')
  for update;
  if target_installation.id is null then return true; end if;
  select * into target_link from atum.app_account_links link
  where link.installation_id = target_installation.id
    and link.authority_state in ('provisional', 'active')
  for update;
  if target_link.id is null then return true; end if;
  update atum.app_account_links link
  set authority_state = 'unlinked', unlinked_at = now()
  where link.id = target_link.id;
  perform atum.record_app_identity_event(
    target_app_id, target_link.established_app_version_id, target_user_id,
    target_installation.id, target_installation.subject_id, target_link.id,
    'link_unlinked', stable_idempotency_key,
    jsonb_build_object('reason', trim(reason_code))
  );
  return true;
end;
$$;

create function atum.revoke_app_installation(
  target_app_id uuid,
  target_user_id uuid,
  reason_code text,
  stable_idempotency_key text
)
returns boolean
language plpgsql
set search_path = ''
as $$
declare
  target_installation atum.app_installations%rowtype;
begin
  if target_app_id is null or target_user_id is null or reason_code is null
     or char_length(trim(reason_code)) not between 1 and 500
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 200 then
    raise exception 'invalid_installation_revocation_reason' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || target_user_id::text, 0
  ));
  select * into target_installation from atum.app_installations installation
  where installation.app_id = target_app_id and installation.user_id = target_user_id
    and installation.status in ('active', 'revoked')
  for update;
  if target_installation.id is null or target_installation.status = 'revoked' then return true; end if;
  update atum.app_installations installation
  set status = 'revoked', revoked_at = now()
  where installation.id = target_installation.id;
  perform atum.record_app_identity_event(
    target_app_id, null, target_user_id, target_installation.id,
    target_installation.subject_id, null, 'installation_revoked',
    stable_idempotency_key, jsonb_build_object('reason', trim(reason_code))
  );
  return true;
end;
$$;

create function atum.merge_app_identity_subjects(
  target_app_id uuid,
  source_user_id uuid,
  target_user_id uuid,
  reason_code text,
  stable_idempotency_key text
)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  source_subject atum.app_subjects%rowtype;
  target_subject atum.app_subjects%rowtype;
  source_installation atum.app_installations%rowtype;
  target_installation atum.app_installations%rowtype;
  source_link atum.app_account_links%rowtype;
  target_link atum.app_account_links%rowtype;
  surviving_subject atum.app_subjects%rowtype;
  surviving_installation atum.app_installations%rowtype;
begin
  if target_app_id is null or source_user_id is null or target_user_id is null
     or source_user_id = target_user_id or reason_code is null
     or char_length(trim(reason_code)) not between 1 and 500
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 200 then
    raise exception 'invalid_identity_merge' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || least(source_user_id, target_user_id)::text, 0
  ));
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || greatest(source_user_id, target_user_id)::text, 0
  ));
  select * into source_subject from atum.app_subjects subject
  where subject.app_id = target_app_id and subject.user_id = source_user_id
    and subject.status = 'active' and subject.is_primary for update;
  if source_subject.id is null then
    return jsonb_build_object('outcome', 'no_source_identity');
  end if;
  select * into source_installation from atum.app_installations installation
  where installation.subject_id = source_subject.id
    and installation.status in ('active', 'revoked') for update;
  if source_installation.id is null then
    raise exception 'identity_merge_state_inconsistent' using errcode = '55000';
  end if;
  select * into target_subject from atum.app_subjects subject
  where subject.app_id = target_app_id and subject.user_id = target_user_id
    and subject.status = 'active' and subject.is_primary for update;
  if target_subject.id is not null then
    select * into target_installation from atum.app_installations installation
    where installation.subject_id = target_subject.id
      and installation.status in ('active', 'revoked') for update;
    if target_installation.id is null then
      raise exception 'identity_merge_state_inconsistent' using errcode = '55000';
    end if;
  end if;
  set constraints atum.app_installations_subject_binding_fk deferred;
  select * into source_link from atum.app_account_links link
  where link.installation_id = source_installation.id
    and link.authority_state in ('provisional', 'active') for update;
  select * into target_link from atum.app_account_links link
  where link.installation_id = target_installation.id
    and link.authority_state in ('provisional', 'active') for update;

  if source_link.id is not null and target_link.id is not null then
    raise exception 'identity_merge_link_conflict' using errcode = '23505';
  end if;

  if target_subject.id is null then
    update atum.app_subjects subject set user_id = target_user_id
    where subject.id = source_subject.id returning * into surviving_subject;
    update atum.app_installations installation set user_id = target_user_id
    where installation.id = source_installation.id returning * into surviving_installation;
  elsif source_link.id is not null and target_link.id is null then
    update atum.app_installations installation
    set status = 'merged', merged_into_installation_id = source_installation.id,
        merged_at = now(), revoked_at = null
    where installation.id = target_installation.id;
    update atum.app_subjects subject
    set status = 'merged_alias', is_primary = false,
        superseded_by_subject_id = source_subject.id, merged_at = now()
    where subject.id = target_subject.id;
    update atum.app_subjects subject set user_id = target_user_id
    where subject.id = source_subject.id returning * into surviving_subject;
    update atum.app_installations installation set user_id = target_user_id
    where installation.id = source_installation.id returning * into surviving_installation;
  else
    update atum.app_installations installation
    set status = 'merged', merged_into_installation_id = target_installation.id,
        user_id = target_user_id, merged_at = now(), revoked_at = null
    where installation.id = source_installation.id;
    update atum.app_subjects subject
    set status = 'merged_alias', is_primary = false, user_id = target_user_id,
        superseded_by_subject_id = target_subject.id, merged_at = now()
    where subject.id = source_subject.id;
    surviving_subject := target_subject;
    surviving_installation := target_installation;
  end if;

  set constraints atum.app_installations_subject_binding_fk immediate;

  perform atum.record_app_identity_event(
    target_app_id, null, target_user_id, surviving_installation.id,
    surviving_subject.id, coalesce(source_link.id, target_link.id),
    case when target_subject.id is null then 'subject_reassigned' else 'subject_merged' end,
    stable_idempotency_key,
    jsonb_build_object('reason', trim(reason_code))
  );
  return jsonb_build_object(
    'outcome', case when target_subject.id is null then 'reassigned' else 'merged' end,
    'installation_id', surviving_installation.id,
    'subject', surviving_subject.subject_token
  );
end;
$$;

create function atum.delete_app_identity(
  target_app_id uuid,
  target_user_id uuid,
  reason_code text,
  stable_idempotency_key text
)
returns boolean
language plpgsql
set search_path = ''
as $$
declare
  target_subject atum.app_subjects%rowtype;
  target_installation atum.app_installations%rowtype;
begin
  if target_app_id is null or target_user_id is null or reason_code is null
     or char_length(trim(reason_code)) not between 1 and 500
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 200 then
    raise exception 'invalid_identity_deletion_reason' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || target_user_id::text, 0
  ));
  select * into target_subject from atum.app_subjects subject
  where subject.app_id = target_app_id and subject.user_id = target_user_id
    and subject.status = 'active' and subject.is_primary for update;
  if target_subject.id is not null then
    select * into target_installation from atum.app_installations installation
    where installation.subject_id = target_subject.id
      and installation.status in ('active', 'revoked') for update;
    if target_installation.id is null then
      raise exception 'identity_deletion_state_inconsistent' using errcode = '55000';
    end if;
  else
    select * into target_subject from atum.app_subjects subject
    where subject.app_id = target_app_id and subject.user_id = target_user_id
      and subject.status <> 'deleted'
    order by subject.created_at desc, subject.id desc
    limit 1 for update;
    select * into target_installation from atum.app_installations installation
    where installation.app_id = target_app_id
      and installation.user_id = target_user_id
      and installation.status <> 'deleted'
    order by (installation.subject_id = target_subject.id) desc,
      installation.installed_at desc, installation.id desc
    limit 1 for update;
    if target_subject.id is null and target_installation.id is null then return true; end if;
    if target_subject.id is null or target_installation.id is null then
      raise exception 'identity_deletion_state_inconsistent' using errcode = '55000';
    end if;
  end if;

  update atum.app_account_links link
  set authority_state = 'deleted', deleted_at = now()
  where link.installation_id in (
      select installation.id
      from atum.app_installations installation
      where installation.app_id = target_app_id
        and installation.user_id = target_user_id
    )
    and link.authority_state not in ('merged', 'deleted');
  update atum.app_installations installation
  set status = 'deleted', user_id = null, deleted_at = now()
  where installation.app_id = target_app_id
    and installation.user_id = target_user_id;
  update atum.app_subjects subject
  set status = 'deleted', user_id = null, is_primary = false,
      deleted_at = now()
  where subject.app_id = target_app_id
    and subject.user_id = target_user_id;
  perform atum.record_app_identity_event(
    target_app_id, null, target_user_id, target_installation.id,
    target_subject.id, null, 'subject_deleted', stable_idempotency_key,
    jsonb_build_object('reason', trim(reason_code))
  );
  return true;
end;
$$;

-- Explicit account-retirement orchestration. This remains private in R3 and is
-- intentionally not installed as an auth.users trigger.
create function atum.delete_all_app_identities(
  target_user_id uuid,
  reason_code text,
  stable_idempotency_key text
)
returns integer
language plpgsql
set search_path = ''
as $$
declare
  identity_app record;
  deleted_count integer := 0;
begin
  if target_user_id is null or reason_code is null
     or char_length(trim(reason_code)) not between 1 and 500
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 160 then
    raise exception 'invalid_account_identity_deletion' using errcode = '22023';
  end if;
  for identity_app in
    select residue.app_id
    from (
      select subject.app_id
      from atum.app_subjects subject
      where subject.user_id = target_user_id and subject.status <> 'deleted'
      union
      select installation.app_id
      from atum.app_installations installation
      where installation.user_id = target_user_id and installation.status <> 'deleted'
    ) residue
    order by residue.app_id
  loop
    perform atum.delete_app_identity(
      identity_app.app_id, target_user_id, reason_code,
      stable_idempotency_key || ':' || identity_app.app_id::text
    );
    deleted_count := deleted_count + 1;
  end loop;
  return deleted_count;
end;
$$;

alter table atum.specialist_turn_jobs
  add column identity_installation_id uuid,
  add column identity_subject_id uuid,
  add constraint specialist_turn_jobs_identity_pins_together_check check (
    (identity_installation_id is null) = (identity_subject_id is null)
  ),
  add constraint specialist_turn_jobs_identity_binding_fk
    foreign key (identity_installation_id, identity_subject_id, app_id)
    references atum.app_installations (id, subject_id, app_id) on delete restrict;

create index specialist_turn_jobs_identity_installation_idx
  on atum.specialist_turn_jobs (identity_installation_id, created_at, id)
  where identity_installation_id is not null;

comment on column atum.specialist_turn_jobs.identity_installation_id is
  'Reserved immutable pairwise installation provenance. R3 leaves it null and adds no population path.';
comment on column atum.specialist_turn_jobs.identity_subject_id is
  'Reserved immutable pairwise subject provenance paired with identity_installation_id.';

create or replace function atum.guard_specialist_turn_job_invocation()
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
    if new.identity_installation_id is not null or new.identity_subject_id is not null then
      raise exception 'r3_identity_pins_are_reserved' using errcode = '22023';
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
  if new.identity_installation_id is distinct from old.identity_installation_id
     or new.identity_subject_id is distinct from old.identity_subject_id then
    raise exception 'invocation_identity_is_immutable' using errcode = '22023';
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

-- These procedures remain EXECUTE-revoked in R3. Definer rights ensure the
-- later membership-fence migration can grant only the fenced procedures and
-- never needs to expose direct table DML to the runtime role.
alter function atum.resolve_or_create_app_installation(uuid,uuid) security definer;
alter function atum.establish_app_account_link(uuid,uuid,uuid,text,uuid,text,text) security definer;
alter function atum.open_app_identity_bridge_window(uuid,timestamptz,text) security definer;
alter function atum.close_app_identity_bridge_window(uuid,text,text) security definer;
alter function atum.grandfather_app_account_link(uuid,uuid,text,text) security definer;
alter function atum.unlink_app_account(uuid,uuid,text,text) security definer;
alter function atum.revoke_app_installation(uuid,uuid,text,text) security definer;
alter function atum.merge_app_identity_subjects(uuid,uuid,uuid,text,text) security definer;
alter function atum.delete_app_identity(uuid,uuid,text,text) security definer;
alter function atum.delete_all_app_identities(uuid,text,text) security definer;

revoke all on function atum.new_pairwise_subject_token()
  from public, anon, authenticated, service_role;
revoke all on function atum.guard_app_subject()
  from public, anon, authenticated, service_role;
revoke all on function atum.guard_app_installation()
  from public, anon, authenticated, service_role;
revoke all on function atum.guard_app_account_link()
  from public, anon, authenticated, service_role;
revoke all on function atum.guard_app_identity_bridge_window()
  from public, anon, authenticated, service_role;
revoke all on function atum.guard_app_identity_event()
  from public, anon, authenticated, service_role;
revoke all on function atum.record_app_identity_event(uuid,uuid,uuid,uuid,uuid,uuid,text,text,jsonb)
  from public, anon, authenticated, service_role;
revoke all on function atum.resolve_or_create_app_installation(uuid,uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum.establish_app_account_link(uuid,uuid,uuid,text,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.open_app_identity_bridge_window(uuid,timestamptz,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.close_app_identity_bridge_window(uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.grandfather_app_account_link(uuid,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.unlink_app_account(uuid,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.revoke_app_installation(uuid,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.merge_app_identity_subjects(uuid,uuid,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.delete_app_identity(uuid,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.delete_all_app_identities(uuid,text,text)
  from public, anon, authenticated, service_role;

do $$
begin
  if exists (select 1 from atum.app_subjects)
     or exists (select 1 from atum.app_installations)
     or exists (select 1 from atum.app_account_links)
     or exists (select 1 from atum.app_identity_bridge_windows)
     or exists (select 1 from atum.app_identity_events) then
    raise exception 'r3_identity_rows_must_not_be_seeded';
  end if;
  if exists (
    select 1 from atum.specialist_turn_jobs
    where identity_installation_id is not null or identity_subject_id is not null
  ) then raise exception 'r3_job_identity_pins_must_remain_unpopulated'; end if;
end;
$$;
