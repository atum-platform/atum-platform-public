-- App-integration security foundation. Migration numbers 0009-0011 remain
-- reserved for media and notifications by docs/PLAN-OF-RECORD.md.

-- Minimal server-owned registry. Public/self-service registration is deferred;
-- these rows give credentials and provenance stable foreign-key identities now.
create table atum.apps (
  id uuid primary key default gen_random_uuid(),
  slug text not null unique check (slug = lower(slug) and slug ~ '^[a-z0-9][a-z0-9-]{1,62}$'),
  display_name text not null check (char_length(trim(display_name)) between 1 and 80),
  verification_tier text not null check (verification_tier in ('unverified', 'verified', 'official')),
  status text not null default 'active' check (status in ('active', 'disabled')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create trigger apps_set_updated_at
  before update on atum.apps
  for each row execute function atum.set_updated_at();

alter table atum.apps enable row level security;
revoke all on atum.apps from public, anon, authenticated;
grant all on atum.apps to service_role;

insert into atum.apps (id, slug, display_name, verification_tier, status) values
  ('00000000-0000-4000-8000-000000000001', 'troly', 'Trợ lý', 'official', 'active'),
  ('00000000-0000-4000-8000-000000000002', 'moon', 'Moon', 'official', 'active'),
  ('00000000-0000-4000-8000-000000000003', 'andy', 'Andy', 'official', 'active'),
  ('00000000-0000-4000-8000-000000000004', 'ben', 'Ben', 'official', 'active'),
  ('00000000-0000-4000-8000-000000000005', 'taylor', 'Taylor', 'official', 'active'),
  ('00000000-0000-4000-8000-000000000099', 'legacy', 'Legacy import', 'unverified', 'disabled')
on conflict (id) do update set
  slug = excluded.slug,
  display_name = excluded.display_name,
  verification_tier = excluded.verification_tier,
  status = excluded.status;

-- Hash-only credential inventory. Multiple active rows permit overlap during
-- rotation. Clear outbound secrets stay in each service's secret manager.
create table atum.app_service_credentials (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete cascade,
  direction text not null check (direction in ('platform_to_app', 'app_to_platform')),
  secret_hash text not null check (secret_hash = lower(secret_hash) and secret_hash ~ '^[0-9a-f]{64}$'),
  scopes text[] not null check (cardinality(scopes) > 0 and array_position(scopes, '') is null),
  not_before timestamptz not null default now(),
  expires_at timestamptz,
  revoked_at timestamptz,
  last_used_at timestamptz,
  created_at timestamptz not null default now(),
  check (expires_at is null or expires_at > not_before),
  unique (direction, secret_hash)
);

create index app_service_credentials_active_app_idx
  on atum.app_service_credentials (app_id, direction, not_before)
  where revoked_at is null;

alter table atum.app_service_credentials enable row level security;
revoke all on atum.app_service_credentials from public, anon, authenticated;
grant all on atum.app_service_credentials to service_role;

-- Provenance now binds to a registered app. Unknown pre-hardening rows are
-- quarantined as legacy instead of preserving a possibly forged specialist.
alter table atum.memory_entries
  add column source_app_id uuid references atum.apps (id);

update atum.memory_entries memory
set source_app_id = app.id
from atum.apps app
where app.slug = lower(memory.source_specialist)
  and app.slug <> 'legacy';

update atum.memory_entries
set source_app_id = '00000000-0000-4000-8000-000000000099',
    source_specialist = 'legacy'
where source_app_id is null;

update atum.memory_entries memory
set source_specialist = app.slug
from atum.apps app
where memory.source_app_id = app.id;

alter table atum.memory_entries alter column source_app_id set not null;
create index memory_entries_source_app_id_idx on atum.memory_entries (source_app_id);

create function atum.enforce_memory_provenance()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  canonical_slug text;
begin
  if tg_op = 'UPDATE' and (
    new.source_app_id is distinct from old.source_app_id
    or new.source_specialist is distinct from old.source_specialist
    or new.source_kind is distinct from old.source_kind
    or new.source_date is distinct from old.source_date
  ) then
    raise exception 'memory provenance is immutable' using errcode = '22023';
  end if;

  select slug into canonical_slug from atum.apps where id = new.source_app_id and status = 'active';
  if canonical_slug is null then
    raise exception 'memory source app is not active' using errcode = '23503';
  end if;
  new.source_specialist := canonical_slug;
  return new;
end;
$$;

revoke all on function atum.enforce_memory_provenance() from public, anon, authenticated;
create trigger memory_entries_enforce_provenance
  before insert or update on atum.memory_entries
  for each row execute function atum.enforce_memory_provenance();

-- Browser-supplied UUIDs remain idempotency keys only. The canonical message
-- identity, authorship, metadata, status, and timestamps are server-written.
create unique index messages_client_idempotency_unique
  on atum.messages (sender_id, (metadata ->> 'client_message_id'))
  where sender_type = 'user' and metadata ? 'client_message_id';

-- Full client-trust audit sweep. Browser reads remain RLS-filtered; all writes
-- that carry ownership, authorship, provenance, status, or time cross an
-- authenticated server route and use the service role.
drop policy if exists "users insert own conversations" on atum.conversations;
revoke all on atum.conversations from authenticated;
grant select on atum.conversations to authenticated;

drop policy if exists "users insert their participant record" on atum.conversation_participants;
drop policy if exists "users update their participant read time" on atum.conversation_participants;
revoke update (read_at, archived_at) on atum.conversation_participants from authenticated;
revoke all on atum.conversation_participants from authenticated;
grant select on atum.conversation_participants to authenticated;

drop policy if exists "users insert text messages in own conversations" on atum.messages;
revoke insert (id, conversation_id, sender_type, sender_id, content, metadata, reply_to_message_id)
  on atum.messages from authenticated;
revoke all on atum.messages from authenticated;
grant select on atum.messages to authenticated;

drop policy if exists "users insert own memory" on atum.memory_entries;
drop policy if exists "users update own memory" on atum.memory_entries;
revoke all on atum.memory_entries from authenticated;
grant select, delete on atum.memory_entries to authenticated;

drop policy if exists "users insert own handle" on atum.handles;
drop policy if exists "users update own handle" on atum.handles;
drop policy if exists "users delete own handle" on atum.handles;
revoke update (display_name, phone_discoverable) on atum.handles from authenticated;
revoke all on atum.handles from authenticated;
grant select on atum.handles to authenticated;

drop policy if exists "users insert own contacts" on atum.contacts;
drop policy if exists "users update own contacts" on atum.contacts;
drop policy if exists "users delete own contacts" on atum.contacts;
revoke all on atum.contacts from authenticated;
grant select on atum.contacts to authenticated;

drop policy if exists "inviters insert own invites" on atum.invites;
drop policy if exists "inviters update own invites" on atum.invites;
drop policy if exists "inviters delete own invites" on atum.invites;
revoke all on atum.invites from authenticated;
grant select on atum.invites to authenticated;

drop policy if exists "users insert own message reactions" on atum.message_reactions;
drop policy if exists "users delete own message reactions" on atum.message_reactions;
revoke all on atum.message_reactions from authenticated;
grant select on atum.message_reactions to authenticated;

drop policy if exists "users insert own specialist interest" on atum.specialist_interest;
drop policy if exists "users delete own specialist interest" on atum.specialist_interest;
revoke all on atum.specialist_interest from authenticated;
grant select on atum.specialist_interest to authenticated;

revoke execute on function atum.lookup_handle(text) from anon, authenticated;
