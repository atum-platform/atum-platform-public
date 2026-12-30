-- Bind every client-supplied anonymous-conversation participant to the calling
-- app independently. Matchmaking intentionally does not require the two users
-- to know each other; it does require the app to have user-authored standing
-- with each of them.
--
-- Reuse 0036's canonical relationship predicate. Its live signals are a
-- user-opened specialist conversation, a user reply in the app's conversation,
-- specialist_interest, and an accepted introduction. A live installation is
-- an additional dormant signal, never the sole basis of this fence. Memory
-- grants are deliberately excluded because they authorize category-scoped read
-- disclosure rather than matching or conversation creation.
--
-- The check is after exact idempotency replay and the disabled-by-default global
-- and policy gates, preserving those semantics exactly. It is before auth.users,
-- block, rate-limit, or foreign-key-sensitive work, and returns one stable status
-- for nonexistent and real-but-unrelated users.

create or replace function atum.create_provider_anonymous_conversation(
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

  if not atum.app_subject_relationship_is_authorized(source_app_id, low_user)
     or not atum.app_subject_relationship_is_authorized(source_app_id, high_user) then
    result_status := 'participant_not_authorized';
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

comment on function atum.create_provider_anonymous_conversation(
  uuid, uuid, text, text, text, uuid, uuid, text, timestamptz, text
) is
  'Creates or replays a provider-owned anonymous conversation only when the authenticated app has independently established user-authored standing with both requested participants. Refusal does not reveal whether either UUID exists.';
