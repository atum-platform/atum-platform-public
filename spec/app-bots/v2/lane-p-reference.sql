-- Phase 0 reference only. Lane P owns the allocated forward migration that
-- copies these pure helpers and replaces the current authority functions.
-- This file is never discovered or applied by Supabase migration tooling.

create or replace function atum_private.app_bot_consent_microseconds(p_at timestamptz)
returns text language sql immutable strict set search_path=pg_catalog,pg_temp as $$
  select to_char(p_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
$$;

create or replace function atum_private.app_bot_v2_conversation_id(
  p_key bytea,
  p_authority text,
  p_app uuid,
  p_principal uuid,
  p_installation uuid,
  p_guest_consent_at timestamptz,
  p_link_epoch integer
) returns uuid language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare message text;
begin
  if octet_length(p_key) <> 32 or p_app is null or p_principal is null or p_installation is null then
    raise exception 'app_bot_invalid' using errcode='22023';
  end if;
  if p_authority='guest' and p_guest_consent_at is not null and p_link_epoch is null then
    message := 'atum.app-bot.dm-guest/2'||E'\n'||p_app::text||E'\n'||p_principal::text||E'\n'
      ||p_installation::text||E'\n'||atum_private.app_bot_consent_microseconds(p_guest_consent_at);
  elsif p_authority='linked' and p_guest_consent_at is null and p_link_epoch>=1 then
    message := 'atum.app-bot.dm-linked/2'||E'\n'||p_app::text||E'\n'||p_principal::text||E'\n'
      ||p_installation::text||E'\n'||p_link_epoch::text;
  else
    raise exception 'app_bot_invalid' using errcode='22023';
  end if;
  return atum_private.app_bot_uuid8(p_key,message);
end $$;

create or replace function atum_private.app_bot_envelope_fingerprint_v2(
  p_turn uuid,
  p_conversation uuid,
  p_subject text,
  p_installation uuid,
  p_authority text,
  p_epoch integer,
  p_locale text,
  p_display_name text,
  p_memory_context uuid
) returns text language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare subject jsonb; payload jsonb;
begin
  if p_turn is null or p_conversation is null or p_subject !~ '^ps_[A-Za-z0-9_-]{8,128}$'
    or p_installation is null or p_locale is null or p_display_name is null or p_memory_context is null
    or not ((p_authority='guest' and p_epoch is null) or (p_authority='linked' and p_epoch>=1)) then
    raise exception 'app_bot_invalid' using errcode='22023';
  end if;
  subject := jsonb_build_object(
    'subject_id',p_subject,'installation_id',p_installation,'authority',p_authority,
    'locale',p_locale,'display_name',p_display_name
  ) || case when p_authority='linked' then jsonb_build_object('link_epoch',p_epoch) else '{}'::jsonb end;
  payload := jsonb_build_object(
    'profile','atum.turn-memory/2','turn_id',p_turn,'conversation_id',p_conversation,
    'subject',subject,'message',jsonb_build_object('attachments','[]'::jsonb),
    'context',jsonb_build_object(
      'channel','atum','client','desktop',
      'capabilities',jsonb_build_object('version',1,'enabled','[]'::jsonb),
      'memory',jsonb_build_object('state','not_supplied','context_id',p_memory_context,'entries','[]'::jsonb),
      'handoff',null
    )
  );
  return encode(sha256(convert_to(atum.action_canonical_json(payload),'UTF8')),'hex');
end $$;

create or replace function atum_private.app_bot_guest_authority_is_current(
  p_principal uuid,
  p_app uuid,
  p_app_version uuid,
  p_installation uuid,
  p_subject text,
  p_guest_consent_at timestamptz
) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; c atum_private.app_bot_consents; link jsonb;
begin
  if p_principal is null or p_app is null or p_app_version is null or p_installation is null
    or p_subject is null or p_guest_consent_at is null then return false; end if;
  select bot.* into b
  from atum_private.app_bots bot
  join atum.apps app on app.id=bot.app_id and app.status='active' and app.active_version_id=p_app_version
  join atum.app_versions version on version.id=p_app_version and version.app_id=app.id
    and version.status='approved' and version.conformance_status='passed'
  where bot.app_id=p_app and bot.guest_enabled and bot.direct_profile='atum.turn-memory/2'
    and (bot.state='active' or bot.state='acceptance' and p_principal=any(bot.acceptance_principals))
  for share of bot,app,version;
  if not found then return false; end if;
  select consent.* into c from atum_private.app_bot_consents consent
  where consent.principal=p_principal and consent.app_id=p_app
    and consent.disclosure_version=b.disclosure_version and consent.revoked_at is null
    and consent.accepted_at=p_guest_consent_at
  for share;
  if not found then return false; end if;
  link := atum.matrix_app_connection_state(p_principal,p_app);
  if link->>'state' not in ('never_linked','unlinked') then return false; end if;
  perform 1 from atum.app_installations installation
  join atum.app_subjects subject on subject.id=installation.subject_id
  where installation.id=p_installation and installation.app_id=p_app and installation.principal=p_principal
    and installation.status='active' and subject.app_id=p_app and subject.principal=p_principal
    and subject.status='active' and subject.is_primary and subject.subject_token=p_subject
  for share of installation,subject;
  return found;
end $$;

-- Lane P must keep these helpers private. The forward migration revokes every
-- role, including service_role; only security-definer platform functions call them.
revoke all on function atum_private.app_bot_consent_microseconds(timestamptz) from public,anon,authenticated,service_role;
revoke all on function atum_private.app_bot_v2_conversation_id(bytea,text,uuid,uuid,uuid,timestamptz,integer) from public,anon,authenticated,service_role;
revoke all on function atum_private.app_bot_envelope_fingerprint_v2(uuid,uuid,text,uuid,text,integer,text,text,uuid) from public,anon,authenticated,service_role;
revoke all on function atum_private.app_bot_guest_authority_is_current(uuid,uuid,uuid,uuid,text,timestamptz) from public,anon,authenticated,service_role;
