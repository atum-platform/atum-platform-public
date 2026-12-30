-- Generic conversation-provider kernel. Apps submit identity-minimal protocol
-- events; Atum selects presentation and atomically creates the anonymous room.

create table atum.conversation_provider_settings (
  singleton boolean primary key default true check (singleton),
  enabled boolean not null default false,
  updated_at timestamptz not null default now()
);

insert into atum.conversation_provider_settings (singleton, enabled)
values (true, false);

create table atum.anonymous_presentation_profiles (
  id text primary key check (
    char_length(id) between 4 and 100
    and id ~ '^[a-z][a-z0-9-]*(\.[a-z][a-z0-9-]*)*\.v[1-9][0-9]*$'
  ),
  default_locale text not null check (default_locale ~ '^[a-z]{2}(-[A-Z]{2})?$'),
  aliases jsonb not null check (
    jsonb_typeof(aliases) = 'array'
    and jsonb_array_length(aliases) between 4 and 128
    and pg_column_size(aliases) <= 32768
  ),
  avatar_keys text[] not null check (
    cardinality(avatar_keys) between 4 and 128
    and array_position(avatar_keys, '') is null
  ),
  source_labels jsonb not null check (
    jsonb_typeof(source_labels) = 'object'
    and pg_column_size(source_labels) <= 4096
  ),
  created_at timestamptz not null default now()
);

create function atum.validate_anonymous_presentation_profile()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  alias_entry jsonb;
  avatar_key text;
begin
  if tg_op <> 'INSERT' then
    raise exception 'presentation_profiles_are_immutable' using errcode = '22023';
  end if;
  if not (new.source_labels ? new.default_locale)
     or jsonb_typeof(new.source_labels -> new.default_locale) <> 'string'
     or char_length(new.source_labels ->> new.default_locale) not between 1 and 120 then
    raise exception 'invalid_presentation_source_labels' using errcode = '22023';
  end if;
  for alias_entry in select value from jsonb_array_elements(new.aliases) loop
    if jsonb_typeof(alias_entry) <> 'object'
       or jsonb_typeof(alias_entry -> 'key') <> 'string'
       or jsonb_typeof(alias_entry -> 'labels') <> 'object'
       or not (alias_entry -> 'labels' ? new.default_locale)
       or char_length(alias_entry #>> array['labels', new.default_locale]) not between 1 and 40 then
      raise exception 'invalid_presentation_alias' using errcode = '22023';
    end if;
  end loop;
  foreach avatar_key in array new.avatar_keys loop
    if avatar_key !~ '^[a-z0-9][a-z0-9-]{1,62}$' then
      raise exception 'invalid_presentation_avatar_key' using errcode = '22023';
    end if;
  end loop;
  return new;
end;
$$;

create trigger anonymous_presentation_profiles_validate
  before insert or update or delete on atum.anonymous_presentation_profiles
  for each row execute function atum.validate_anonymous_presentation_profile();

create table atum.conversation_provider_policies (
  app_id uuid not null references atum.apps (id) on delete cascade,
  policy_id text not null check (
    char_length(policy_id) between 4 and 100
    and policy_id ~ '^[a-z][a-z0-9-]*(\.[a-z][a-z0-9-]*)*\.v[1-9][0-9]*$'
  ),
  presentation_profile_id text not null references atum.anonymous_presentation_profiles (id),
  status text not null default 'disabled' check (status in ('enabled', 'disabled')),
  rate_limit_count integer not null default 30 check (rate_limit_count between 1 and 1000),
  rate_limit_window_seconds integer not null default 60
    check (rate_limit_window_seconds between 1 and 86400),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (app_id, policy_id)
);

create trigger conversation_provider_policies_set_updated_at
  before update on atum.conversation_provider_policies
  for each row execute function atum.set_updated_at();

create sequence atum.anonymous_room_code_seq
  as bigint minvalue 1 maxvalue 1073741823 no cycle;

create function atum.anonymous_room_code(code_number bigint)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  alphabet constant text := '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';
  value bigint := code_number;
  result text := '';
  position integer;
begin
  if value not between 1 and 1073741823 then
    raise exception 'anonymous_room_code_exhausted' using errcode = '22023';
  end if;
  for position in 1..6 loop
    result := substr(alphabet, (value % 32)::integer + 1, 1) || result;
    value := value / 32;
  end loop;
  return result;
end;
$$;

create table atum.conversation_provider_events (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  credential_id uuid not null references atum.app_service_credentials (id) on delete restrict,
  idempotency_key text not null check (
    char_length(idempotency_key) between 1 and 200
    and idempotency_key ~ '^[A-Za-z0-9][A-Za-z0-9._:-]*$'
  ),
  external_ref_type text not null check (
    char_length(external_ref_type) between 1 and 63
    and external_ref_type ~ '^[a-z][a-z0-9-]*(\.[a-z][a-z0-9-]*)*$'
  ),
  external_ref_id text not null check (
    char_length(external_ref_id) between 1 and 200
    and external_ref_id ~ '^[A-Za-z0-9][A-Za-z0-9._:-]*$'
  ),
  first_user_id uuid references auth.users (id) on delete set null,
  second_user_id uuid references auth.users (id) on delete set null,
  mode text not null check (mode = 'anonymous'),
  policy_id text not null,
  source_occurred_at timestamptz not null,
  request_fingerprint text not null check (
    request_fingerprint = lower(request_fingerprint)
    and request_fingerprint ~ '^[0-9a-f]{64}$'
  ),
  conversation_id uuid not null unique references atum.conversations (id) on delete restrict,
  created_at timestamptz not null default now(),
  foreign key (app_id, policy_id)
    references atum.conversation_provider_policies (app_id, policy_id) on delete restrict,
  unique (app_id, idempotency_key),
  unique (app_id, external_ref_type, external_ref_id),
  check (
    first_user_id is null
    or second_user_id is null
    or first_user_id::text < second_user_id::text
  )
);

create table atum.conversation_anonymous_presentations (
  conversation_id uuid primary key references atum.conversations (id) on delete restrict,
  app_id uuid not null,
  policy_id text not null,
  presentation_profile_id text not null references atum.anonymous_presentation_profiles (id),
  locale text not null,
  alias_key text not null check (alias_key ~ '^[a-z0-9][a-z0-9-]{1,62}$'),
  alias_label text not null check (char_length(alias_label) between 1 and 40),
  avatar_key text not null check (avatar_key ~ '^[a-z0-9][a-z0-9-]{1,62}$'),
  room_code text not null unique check (room_code ~ '^[23456789A-HJ-NP-Z]{6}$'),
  source_label text not null check (char_length(source_label) between 1 and 120),
  created_at timestamptz not null default now(),
  revealed_at timestamptz,
  foreign key (app_id, policy_id)
    references atum.conversation_provider_policies (app_id, policy_id) on delete restrict
);

create table atum.conversation_provider_audits (
  id bigint generated always as identity primary key,
  event_id uuid not null references atum.conversation_provider_events (id) on delete restrict,
  source_app_id uuid not null references atum.apps (id) on delete restrict,
  credential_id uuid not null references atum.app_service_credentials (id) on delete restrict,
  idempotency_key text not null,
  external_ref_type text not null,
  external_ref_id text not null,
  source_occurred_at timestamptz not null,
  request_fingerprint text not null,
  conversation_id uuid not null references atum.conversations (id) on delete restrict,
  outcome text not null check (outcome in ('created', 'replayed')),
  recorded_at timestamptz not null default now()
);

alter table atum.conversation_provider_settings enable row level security;
alter table atum.anonymous_presentation_profiles enable row level security;
alter table atum.conversation_provider_policies enable row level security;
alter table atum.conversation_provider_events enable row level security;
alter table atum.conversation_anonymous_presentations enable row level security;
alter table atum.conversation_provider_audits enable row level security;

revoke all on atum.conversation_provider_settings from public, anon, authenticated;
revoke all on atum.anonymous_presentation_profiles from public, anon, authenticated;
revoke all on atum.conversation_provider_policies from public, anon, authenticated;
revoke all on atum.conversation_provider_events from public, anon, authenticated;
revoke all on atum.conversation_anonymous_presentations from public, anon, authenticated;
revoke all on atum.conversation_provider_audits from public, anon, authenticated;
grant all on atum.conversation_provider_settings to service_role;
grant all on atum.anonymous_presentation_profiles to service_role;
grant all on atum.conversation_provider_policies to service_role;
grant all on atum.conversation_provider_events to service_role;
grant all on atum.conversation_anonymous_presentations to service_role;
grant select, insert on atum.conversation_provider_audits to service_role;
grant usage, select on sequence atum.anonymous_room_code_seq to service_role;

create function atum.get_anonymous_conversation_presentations()
returns table (
  conversation_id uuid,
  policy_id text,
  alias_label text,
  avatar_key text,
  room_code text,
  source_label text
)
language sql
stable
security definer
set search_path = ''
as $$
  select
    presentation.conversation_id,
    presentation.policy_id,
    presentation.alias_label,
    presentation.avatar_key,
    presentation.room_code,
    presentation.source_label
  from atum.conversation_anonymous_presentations presentation
  join atum.conversation_participants participant
    on participant.conversation_id = presentation.conversation_id
   and participant.participant_type = 'user'
   and participant.user_id = (select auth.uid())
  where presentation.revealed_at is null;
$$;

create function atum.create_provider_anonymous_conversation(
  source_app_id uuid,
  source_credential_id uuid,
  request_idempotency_key text,
  request_external_ref_type text,
  request_external_ref_id text,
  first_user uuid,
  second_user uuid,
  request_policy_id text,
  request_occurred_at timestamptz,
  request_fingerprint text
)
returns table (
  result_status text,
  result_event_id uuid,
  result_conversation_id uuid,
  result_created_at timestamptz,
  result_retry_after_seconds integer
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  normalized_idempotency_key text := btrim(coalesce(request_idempotency_key, ''));
  normalized_external_type text := btrim(coalesce(request_external_ref_type, ''));
  normalized_external_id text := btrim(coalesce(request_external_ref_id, ''));
  normalized_policy_id text := lower(btrim(coalesce(request_policy_id, '')));
  normalized_fingerprint text := lower(btrim(coalesce(request_fingerprint, '')));
  low_user uuid;
  high_user uuid;
  event_lock text;
  external_lock text;
  existing_event atum.conversation_provider_events%rowtype;
  target_policy atum.conversation_provider_policies%rowtype;
  target_profile atum.anonymous_presentation_profiles%rowtype;
  rate_verdict record;
  room_number bigint;
  room_code_value text;
  alias_entry jsonb;
  alias_key_value text;
  alias_label_value text;
  avatar_key_value text;
  source_label_value text;
  new_conversation_id uuid;
  new_event_id uuid;
  new_event_created_at timestamptz;
begin
  if not exists (
    select 1
    from atum.apps app
    where app.id = source_app_id and app.status = 'active'
  ) or not exists (
    select 1
    from atum.app_service_credentials credential
    where credential.id = source_credential_id
      and credential.app_id = source_app_id
      and credential.direction = 'app_to_platform'
      and 'conversations.write' = any(credential.scopes)
      and credential.not_before <= now()
      and (credential.expires_at is null or credential.expires_at > now())
      and credential.revoked_at is null
  ) then
    raise exception 'unauthorized_provider' using errcode = '42501';
  end if;
  if normalized_idempotency_key !~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,199}$'
     or normalized_external_type !~ '^[a-z][a-z0-9-]*(\.[a-z][a-z0-9-]*)*$'
     or char_length(normalized_external_type) > 63
     or normalized_external_id !~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,199}$'
     or normalized_policy_id !~ '^[a-z][a-z0-9-]*(\.[a-z][a-z0-9-]*)*\.v[1-9][0-9]*$'
     or char_length(normalized_policy_id) > 100
     or normalized_fingerprint !~ '^[0-9a-f]{64}$'
     or request_occurred_at is null
     or first_user is null
     or second_user is null
     or first_user = second_user then
    result_status := 'invalid_request';
    return next;
    return;
  end if;

  if first_user::text < second_user::text then
    low_user := first_user;
    high_user := second_user;
  else
    low_user := second_user;
    high_user := first_user;
  end if;

  event_lock := 'conversation-provider:' || source_app_id::text || ':idempotency:' || normalized_idempotency_key;
  external_lock := 'conversation-provider:' || source_app_id::text || ':external:' ||
    normalized_external_type || ':' || normalized_external_id;
  perform pg_advisory_xact_lock(hashtextextended(least(event_lock, external_lock), 0));
  perform pg_advisory_xact_lock(hashtextextended(greatest(event_lock, external_lock), 0));

  select * into existing_event
  from atum.conversation_provider_events event
  where event.app_id = source_app_id
    and event.idempotency_key = normalized_idempotency_key;
  if found then
    if existing_event.request_fingerprint <> normalized_fingerprint then
      result_status := 'idempotency_conflict';
      return next;
      return;
    end if;
    insert into atum.conversation_provider_audits (
      event_id, source_app_id, credential_id, idempotency_key,
      external_ref_type, external_ref_id, source_occurred_at,
      request_fingerprint, conversation_id, outcome
    ) values (
      existing_event.id, source_app_id, source_credential_id, normalized_idempotency_key,
      normalized_external_type, normalized_external_id, request_occurred_at,
      normalized_fingerprint, existing_event.conversation_id, 'replayed'
    );
    result_status := 'replayed';
    result_event_id := existing_event.id;
    result_conversation_id := existing_event.conversation_id;
    result_created_at := existing_event.created_at;
    return next;
    return;
  end if;

  if exists (
    select 1
    from atum.conversation_provider_events event
    where event.app_id = source_app_id
      and event.external_ref_type = normalized_external_type
      and event.external_ref_id = normalized_external_id
  ) then
    result_status := 'external_reference_conflict';
    return next;
    return;
  end if;

  if not coalesce((
    select settings.enabled
    from atum.conversation_provider_settings settings
    where settings.singleton
  ), false) then
    result_status := 'conversation_unavailable';
    return next;
    return;
  end if;

  select * into target_policy
  from atum.conversation_provider_policies policy
  where policy.app_id = source_app_id
    and policy.policy_id = normalized_policy_id
    and policy.status = 'enabled';
  if not found then
    result_status := 'policy_not_allowed';
    return next;
    return;
  end if;

  perform pg_advisory_xact_lock(hashtextextended(low_user::text || ':' || high_user::text, 0));
  if not exists (select 1 from auth.users where id = low_user)
     or not exists (select 1 from auth.users where id = high_user)
     or exists (
       select 1
       from atum.blocks block
       where (block.blocker_user_id = low_user and block.blocked_user_id = high_user)
          or (block.blocker_user_id = high_user and block.blocked_user_id = low_user)
     ) then
    result_status := 'participant_unavailable';
    return next;
    return;
  end if;

  select * into rate_verdict
  from atum.check_rate_limit(
    'conversation-provider:' || source_app_id::text || ':' || normalized_policy_id,
    target_policy.rate_limit_count,
    target_policy.rate_limit_window_seconds
  );
  if not rate_verdict.allowed then
    result_status := 'rate_limited';
    result_retry_after_seconds := rate_verdict.retry_after_seconds;
    return next;
    return;
  end if;

  select * into target_profile
  from atum.anonymous_presentation_profiles profile
  where profile.id = target_policy.presentation_profile_id;
  if not found then
    result_status := 'conversation_unavailable';
    return next;
    return;
  end if;

  room_number := nextval('atum.anonymous_room_code_seq');
  room_code_value := atum.anonymous_room_code(room_number);
  alias_entry := target_profile.aliases -> (
    ((room_number - 1) % jsonb_array_length(target_profile.aliases))::integer
  );
  alias_key_value := alias_entry ->> 'key';
  alias_label_value := coalesce(
    alias_entry #>> array['labels', target_profile.default_locale],
    alias_entry #>> '{labels,en}',
    alias_key_value
  );
  avatar_key_value := target_profile.avatar_keys[
    ((room_number - 1) % cardinality(target_profile.avatar_keys))::integer + 1
  ];
  source_label_value := coalesce(
    target_profile.source_labels ->> target_profile.default_locale,
    target_profile.source_labels ->> 'en'
  );

  insert into atum.conversations (user_id, specialist, mode, policy_id)
  values (null, null, 'anonymous', normalized_policy_id)
  returning id into new_conversation_id;

  insert into atum.conversation_participants (
    conversation_id, participant_type, user_id, display_name
  ) values
    (new_conversation_id, 'user', low_user, null),
    (new_conversation_id, 'user', high_user, null);

  insert into atum.conversation_participant_settings (
    conversation_id, user_id, anon_key
  ) values
    (new_conversation_id, low_user, 'p1'),
    (new_conversation_id, high_user, 'p2');

  insert into atum.conversation_anonymous_presentations (
    conversation_id, app_id, policy_id, presentation_profile_id, locale,
    alias_key, alias_label, avatar_key, room_code, source_label
  ) values (
    new_conversation_id, source_app_id, normalized_policy_id,
    target_profile.id, target_profile.default_locale, alias_key_value,
    alias_label_value, avatar_key_value, room_code_value, source_label_value
  );

  insert into atum.conversation_provider_events (
    app_id, credential_id, idempotency_key, external_ref_type, external_ref_id,
    first_user_id, second_user_id, mode, policy_id, source_occurred_at,
    request_fingerprint, conversation_id
  ) values (
    source_app_id, source_credential_id, normalized_idempotency_key,
    normalized_external_type, normalized_external_id, low_user, high_user,
    'anonymous', normalized_policy_id, request_occurred_at,
    normalized_fingerprint, new_conversation_id
  ) returning id, created_at into new_event_id, new_event_created_at;

  insert into atum.conversation_provider_audits (
    event_id, source_app_id, credential_id, idempotency_key,
    external_ref_type, external_ref_id, source_occurred_at,
    request_fingerprint, conversation_id, outcome
  ) values (
    new_event_id, source_app_id, source_credential_id, normalized_idempotency_key,
    normalized_external_type, normalized_external_id, request_occurred_at,
    normalized_fingerprint, new_conversation_id, 'created'
  );

  result_status := 'created';
  result_event_id := new_event_id;
  result_conversation_id := new_conversation_id;
  result_created_at := new_event_created_at;
  return next;
end;
$$;

revoke all on function atum.validate_anonymous_presentation_profile()
  from public, anon, authenticated;
revoke all on function atum.anonymous_room_code(bigint)
  from public, anon, authenticated;
revoke all on function atum.get_anonymous_conversation_presentations()
  from public, anon;
revoke all on function atum.create_provider_anonymous_conversation(
  uuid, uuid, text, text, text, uuid, uuid, text, timestamptz, text
) from public, anon, authenticated;
grant execute on function atum.get_anonymous_conversation_presentations()
  to authenticated;
grant execute on function atum.create_provider_anonymous_conversation(
  uuid, uuid, text, text, text, uuid, uuid, text, timestamptz, text
) to service_role;
