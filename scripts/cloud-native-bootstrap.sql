-- Native test environment only. This supplies external Supabase schemas, not
-- cloud tables/functions. Legacy outbound cron/HTTP are deliberately inert.
alter database postgres set atum.cloud_native_test='true';
create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;
create role authenticator nologin;
create schema auth;
create schema extensions;
create schema storage;
create schema vault;
create schema net;
create schema cron;
create schema realtime;
create extension pgcrypto with schema extensions;
create extension pgtap;
create table realtime.messages (id bigint primary key, extension text, event text,
  topic text, payload jsonb, private boolean);
alter table realtime.messages enable row level security;
create function realtime.topic() returns text language sql stable as $$
  select current_setting('realtime.topic',true)
$$;
create function realtime.send(jsonb,text,text,boolean) returns void language sql as $$ select $$;
create function auth.uid() returns uuid language sql stable as $$
  select coalesce(nullif(current_setting('request.jwt.claim.sub',true),''),
    nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub')::uuid
$$;
create table auth.users (
  id uuid primary key, instance_id uuid, aud text, role text, email text,
  encrypted_password text, email_confirmed_at timestamptz,
  raw_app_meta_data jsonb, raw_user_meta_data jsonb,
  created_at timestamptz, updated_at timestamptz, phone text, phone_confirmed_at timestamptz,
  deleted_at timestamptz, banned_until timestamptz, is_anonymous boolean default false
);
create table storage.buckets (
  id text primary key, name text, public boolean, file_size_limit bigint,
  allowed_mime_types text[]
);
create table storage.objects (
  id uuid primary key,
  bucket_id text,
  name text,
  owner uuid,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  last_accessed_at timestamptz not null default clock_timestamp()
);
create table vault.decrypted_secrets (name text, decrypted_secret text);
create table cron.job (jobid bigint generated always as identity primary key,
  jobname text, schedule text, command text);
create function cron.unschedule(bigint) returns boolean language sql as $$
  with deleted as (delete from cron.job where jobid=$1 returning 1)
  select exists(select 1 from deleted)
$$;
create function cron.schedule(text,text,text) returns bigint language sql as $$
  insert into cron.job(jobname,schedule,command) values($1,$2,$3) returning jobid
$$;
create function net.http_post(url text, headers jsonb, body jsonb,
  timeout_milliseconds integer) returns bigint language plpgsql as $$
begin raise exception 'native_test_outbound_http_forbidden'; end
$$;
grant usage on schema auth,public to anon,authenticated,service_role;

-- Match Supabase's external schema visibility. Denial tests must reach the
-- application's RLS/authorization layer, not fail early on a missing mock grant.
grant usage on schema extensions,realtime to anon,authenticated,service_role;
grant select,insert,update,delete on realtime.messages to authenticated,service_role;
