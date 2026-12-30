-- Disposable prerequisites for the focused 0171 migration proof.  These keep
-- the Matrix preference, cloud-pet and owner/assistant shapes from the real
-- migrations while avoiding every unrelated Supabase service.
create extension if not exists pgcrypto;
do $$
begin
  if not exists(select 1 from pg_roles where rolname='anon') then create role anon nologin; end if;
  if not exists(select 1 from pg_roles where rolname='authenticated') then create role authenticated nologin; end if;
  if not exists(select 1 from pg_roles where rolname='service_role') then create role service_role nologin; end if;
  if not exists(select 1 from pg_roles where rolname='ledger_service') then create role ledger_service nologin; end if;
end $$;
create schema if not exists auth;
create schema if not exists storage;
create schema if not exists atum;
create schema if not exists atum_private;
create table auth.users (
  id uuid primary key, instance_id uuid, aud text, role text, email text,
  encrypted_password text, email_confirmed_at timestamptz, raw_app_meta_data jsonb,
  raw_user_meta_data jsonb, created_at timestamptz, updated_at timestamptz, phone text
);
create function auth.uid() returns uuid language sql stable as $$ select null::uuid $$;
create table storage.buckets (
  id text primary key, name text not null, public boolean not null,
  file_size_limit bigint, allowed_mime_types text[]
);
create table atum.assistants (
  id uuid primary key default gen_random_uuid(),
  owner_user_id uuid references auth.users(id),
  identity_id uuid,
  display_name text not null default 'Trợ lý',
  is_default boolean not null default false,
  status text not null default 'active'
);
create table atum.conversations (id uuid primary key, user_id uuid);
create table atum.conversation_participants (
  conversation_id uuid, participant_type text, user_id uuid, left_at timestamptz
);
