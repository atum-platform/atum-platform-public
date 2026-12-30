-- 0082 — network origins an app view may reach, bound to an app version.
--
-- An app view runs a third-party web app in a per-account partition whose
-- request filter admits exactly one origin: the app's `web_origin`. Real apps
-- talk to their own backend from the browser (Supabase auth, REST, realtime),
-- so that filter silently breaks them: the page loads, its data calls are
-- cancelled, and it renders empty with nothing to report.
--
-- The fix is an allowlist, and its shape is the point:
--
--   * Server-authored. An app cannot widen its own reach at runtime.
--   * Bound to `app_version_id`, like the launch declaration. Network reach is
--     part of a deployed build's capability set, so it rolls forward and back
--     with a version repin instead of outliving the code it was granted for.
--   * Immutable once written, for the same reason the launch declaration is.
--   * Exact origins, never patterns, and a closed set of kinds. `connect` is
--     data connectivity only (fetch/XHR and websockets); it never authorizes a
--     document, script, worker, stylesheet, image, media, frame, beacon, or
--     report. A kind nobody has implemented is refused, not ignored.
--
-- Reach is capped: no app needs many, and a long list is a review failure
-- rather than a need.

-- A version that has ever been activated can never widen its reach again, so
-- that fact must be as durable as the grant it gates. `app_trust_events` is
-- not the place for it: it carries no append-only guard, and repository code
-- already deletes from it, so deleting one row would quietly reopen widening.
-- The fact lives on the version instead, is stamped on activation, and can
-- only ever go from unset to set.
alter table atum.app_versions
  add column if not exists first_activated_at timestamptz;

comment on column atum.app_versions.first_activated_at is
  'When this version first became an app''s active version. Monotonic; see 0082.';

-- Versions activated before this migration are frozen from the ledger's own
-- record, and anything active right now is stamped regardless.
update atum.app_versions version_entry
   set first_activated_at = earliest.occurred_at
  from (
    select event.app_version_id, pg_catalog.min(event.occurred_at) as occurred_at
    from atum.app_trust_events event
    where event.event_type = 'version_activated' and event.app_version_id is not null
    group by event.app_version_id
  ) as earliest
 where earliest.app_version_id = version_entry.id
   and version_entry.first_activated_at is null;

update atum.app_versions version_entry
   set first_activated_at = pg_catalog.now()
  from atum.apps app
 where app.active_version_id = version_entry.id
   and version_entry.first_activated_at is null;

create function atum.guard_app_version_first_activation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if old.first_activated_at is not null
     and new.first_activated_at is distinct from old.first_activated_at then
    raise exception 'app_version_first_activation_is_monotonic' using errcode = '22023';
  end if;

  return new;
end;
$$;

create trigger app_versions_first_activation_guard
  before update on atum.app_versions
  for each row execute function atum.guard_app_version_first_activation();

create function atum.stamp_app_version_first_activation()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.active_version_id is not null
     and (tg_op = 'INSERT' or new.active_version_id is distinct from old.active_version_id) then
    update atum.app_versions version_entry
       set first_activated_at = pg_catalog.now()
     where version_entry.id = new.active_version_id
       and version_entry.first_activated_at is null;
  end if;

  return null;
end;
$$;

create trigger apps_after_version_activation_stamp
  after insert or update of active_version_id on atum.apps
  for each row execute function atum.stamp_app_version_first_activation();

revoke all on function atum.guard_app_version_first_activation()
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.stamp_app_version_first_activation()
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;

-- The launch validator accepts an optional trailing slash, which `URL.origin`
-- never produces. A row it accepts but the endpoint rejects would 503 that
-- app's manifest forever, so network origins get their own grammar: canonical
-- WHATWG origin, plus the DNS length limits the wire will enforce anyway.
create function atum_private.app_network_origin_valid(candidate text)
returns boolean
language plpgsql
immutable
set search_path = ''
as $$
declare
  host_part text;
  label text;
begin
  if candidate is null or octet_length(candidate) > 2048 then return false; end if;
  if not atum_private.app_launch_origin_valid(candidate) then return false; end if;
  if candidate like '%/' then return false; end if;

  -- Past 'https://' is the authority; split off any port.
  host_part := pg_catalog.split_part(pg_catalog.substr(candidate, 9), ':', 1);
  if pg_catalog.length(host_part) > 253 then return false; end if;

  foreach label in array pg_catalog.string_to_array(host_part, '.') loop
    if pg_catalog.length(label) > 63 then return false; end if;
  end loop;

  return true;
end;
$$;

create table atum.app_version_network_origins (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  app_version_id uuid not null,
  origin text not null check (atum_private.app_network_origin_valid(origin)),
  kinds text[] not null check (
    pg_catalog.array_ndims(kinds) = 1
    and pg_catalog.cardinality(kinds) = 1
    and kinds <@ array['connect']::text[]
  ),
  created_at timestamptz not null default now(),
  unique (app_version_id, origin),
  constraint app_version_network_origins_version_binding_fk
    foreign key (app_version_id, app_id)
    references atum.app_versions (id, app_id) on delete restrict
);

comment on table atum.app_version_network_origins is
  'Origins an app view may reach for data, per app version. Immutable; see 0082.';

create index app_version_network_origins_version_idx
  on atum.app_version_network_origins (app_version_id);

-- A grant that can be edited in place is a grant that can be widened under
-- code already running. Rows are written once and read thereafter.
create function atum.guard_app_version_network_origin()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op in ('UPDATE', 'DELETE') then
    raise exception 'app_version_network_origin_is_immutable' using errcode = '22023';
  end if;

  -- Row immutability alone would still let the *set* grow under a running
  -- build. A declaration is therefore writable only before its version has
  -- ever been activated: prepare, then repin, which is the promotion order
  -- the launch declaration already requires.
  --
  -- "Currently active" is not enough — an operator could repin away, widen
  -- the old version, and repin back, which is exactly the widening of already
  -- reviewed code this table exists to prevent. `first_activated_at` records
  -- that the version was ever live and can only go from unset to set.
  if exists (
    select 1 from atum.app_versions version_entry
    where version_entry.id = new.app_version_id
      and version_entry.first_activated_at is not null
  ) then
    raise exception 'app_version_network_origin_version_activated' using errcode = '22023';
  end if;

  if (select count(*) from atum.app_version_network_origins entry
        where entry.app_version_id = new.app_version_id) >= 8 then
    raise exception 'app_version_network_origin_limit' using errcode = '22023';
  end if;

  return new;
end;
$$;

create trigger app_version_network_origins_guard
  before insert or update or delete on atum.app_version_network_origins
  for each row execute function atum.guard_app_version_network_origin();

alter table atum.app_version_network_origins enable row level security;
revoke all on table atum.app_version_network_origins
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.guard_app_version_network_origin()
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;

-- Registration: the version must belong to the app, and an origin is only
-- declarable for a version that is approved and conformance-passed, so a
-- grant cannot be parked on a version nobody reviewed.
create function atum.register_app_version_network_origin(
  target_app_id uuid,
  target_app_version_id uuid,
  target_origin text,
  target_kinds text[]
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  entry_id uuid;
begin
  if target_app_id is null or target_app_version_id is null or target_origin is null or target_kinds is null then
    raise exception 'app_network_origin_invalid_request' using errcode = '22023';
  end if;

  -- Lock the version first: the cap below is a count, and two registrations
  -- observing seven rows would otherwise both commit and leave nine, which
  -- the endpoint's own schema then refuses for every request.
  if not exists (
    select 1
    from atum.app_versions version_entry
    where version_entry.id = target_app_version_id
      and version_entry.app_id = target_app_id
      and version_entry.status = 'approved'
      and version_entry.conformance_status = 'passed'
    for update
  ) then
    raise exception 'app_network_origin_requires_approved_version' using errcode = '22023';
  end if;

  insert into atum.app_version_network_origins (app_id, app_version_id, origin, kinds)
  values (target_app_id, target_app_version_id, target_origin, target_kinds)
  returning id into entry_id;

  return entry_id;
end;
$$;

-- The manifest reads exactly the pinned version's declaration, the same way
-- the launch declaration is read: never the newest row, never another
-- version's.
-- Returns the version it read alongside the origins, the way the launch
-- declaration does. Without it a caller that read `active_version_id`
-- separately could pair one version's id with another's grants across a
-- repin, and never know.
create function atum.app_network_declaration(target_app_id uuid)
returns jsonb
language sql
security definer
set search_path = ''
as $$
  select pg_catalog.jsonb_build_object(
    'app_version_id', app.active_version_id,
    'network_origins', coalesce(
      (
        select pg_catalog.jsonb_agg(
          pg_catalog.jsonb_build_object('origin', entry.origin, 'kinds', pg_catalog.to_jsonb(entry.kinds))
          order by entry.origin
        )
        from atum.app_version_network_origins entry
        where entry.app_id = app.id and entry.app_version_id = app.active_version_id
      ),
      '[]'::jsonb
    )
  )
  from atum.apps app
  join atum.app_versions version_entry
    on version_entry.id = app.active_version_id
   and version_entry.app_id = app.id
   and version_entry.status = 'approved'
   and version_entry.conformance_status = 'passed'
  where app.id = target_app_id and app.status = 'active';
$$;

revoke all on function atum_private.app_network_origin_valid(text)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.register_app_version_network_origin(uuid, uuid, text, text[])
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.app_network_declaration(uuid)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;

-- The shell reads the declaration to build the manifest; nothing else may.
grant execute on function atum.app_network_declaration(uuid) to service_role;
