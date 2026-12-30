-- Provider-owned native intake. Registration opt-in comes through the reviewed
-- manifest digest of the active version. This migration makes no app opt in.
begin;

create table atum_private.app_intake_sessions (
  id uuid primary key default gen_random_uuid(),
  principal uuid not null references atum.principals(id) on delete cascade,
  app_id uuid not null references atum.apps(id) on delete restrict,
  app_version_id uuid not null references atum.app_versions(id) on delete restrict,
  initiation_id uuid not null,
  installation_id uuid not null references atum.app_installations(id) on delete cascade,
  link_epoch integer not null check (link_epoch > 0),
  consent_at timestamptz not null,
  origin text not null,
  locale text not null check (length(locale) <= 32 and locale ~ '^[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8})*$'),
  token text not null check (token ~ '^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$'),
  token_hash text generated always as (encode(extensions.digest(token, 'sha256'), 'hex')) stored unique,
  issued_at timestamptz not null,
  expires_at timestamptz not null check (expires_at > issued_at and expires_at <= issued_at + interval '5 minutes'),
  receipt text check (receipt ~ '^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$'),
  receipt_expires_at timestamptz,
  room_id text,
  unique (principal, app_id, initiation_id, locale),
  check ((receipt is null) = (receipt_expires_at is null)),
  check (room_id is null or receipt is not null)
);
create index app_intake_sessions_installation on atum_private.app_intake_sessions(installation_id);
create index app_intake_sessions_expiry on atum_private.app_intake_sessions
  ((greatest(receipt_expires_at, expires_at)), id);
alter table atum_private.app_intake_sessions enable row level security;
revoke all on atum_private.app_intake_sessions from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- Keep random response material only in this private table, so an ambiguous
-- response can be retried without deriving secrets or minting multiple grants.
create function atum_private.app_intake_random()
returns text language sql volatile set search_path = pg_catalog, pg_temp as $$
  select rtrim(translate(encode(extensions.gen_random_bytes(32), 'base64'), '+/', '-_'), '=');
$$;

create function atum_private.app_intake_binding(s atum_private.app_intake_sessions)
returns jsonb language sql immutable strict set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object(
    'app_version_id', s.app_version_id, 'initiation_id', s.initiation_id,
    'link_epoch', s.link_epoch, 'session_id', s.id);
$$;

-- The link resolver holds existing shared identity/admission locks for
-- the transaction. The settled lifecycle event binds this exact link epoch to
-- its consumed initiation. For an older ready link without a consumed row,
-- the existing event ID is an opaque resume identifier, bound to that same epoch.
create function atum_private.app_intake_link(
  p_principal uuid, p_app uuid, p_version uuid, p_digest text
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  link jsonb;
  initiation uuid;
begin
  -- Match launch redemption's identity -> app -> grant order. The general
  -- connection-state reader deliberately does not lock the app row.
  if not pg_try_advisory_xact_lock_shared(atum_private.app_owner_lock_key('identity', p_app, null, p_principal)) then
    raise lock_not_available using message = 'app_intake_busy';
  end if;
  perform 1 from atum.apps a
    where a.id = p_app and a.status = 'active' and a.active_version_id = p_version
    for share nowait;
  if not found then return null; end if;
  perform 1 from atum.app_versions v
    where v.id = p_version and v.app_id = p_app and v.runtime_kind = 'remote'
      and v.status = 'approved' and v.conformance_status = 'passed' and v.manifest_digest = p_digest
    for share nowait;
  if not found then return null; end if;

  link := atum.matrix_app_connection_state(p_principal, p_app);
  if link->>'reason' in ('identity_busy', 'principal_busy') then
    raise lock_not_available using message = 'app_intake_busy';
  end if;
  if link->>'available' is distinct from 'true'
    or coalesce(link->>'state', '') not in ('linked', 'never_linked', 'unlinked') then
    return null;
  end if;
  if link->>'state' <> 'linked' or link->>'readiness' <> 'ready' then return link; end if;

  select coalesce(i.id, e.event_id) into initiation
    from atum.app_claim_lifecycle_outbox e
    left join atum.app_link_initiations i on i.claim_id = e.claim_id and i.app_id = e.app_id
      and i.principal = p_principal and i.state = 'consumed'
    where e.app_id = p_app and e.installation_id = (link->>'installation_id')::uuid
      and e.link_epoch = (link->>'link_epoch')::integer and e.delivered_at is not null
      and e.event_type = 'claim.redeemed' and e.wire_profile = 'atum.app-lifecycle/2'
    order by e.created_at desc, e.id, i.consumed_at desc, i.id limit 1;
  if not found then return null; end if;
  return link || jsonb_build_object('intake_initiation_id', initiation);
end;
$$;

create function atum.app_bot_intake_setup(p_principal uuid, p_app uuid, p_version uuid, p_digest text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  link jsonb;
  response jsonb := jsonb_build_object('profile', 'atum.app-intake-direct/1', 'app_version_id', p_version);
begin
  link := atum_private.app_intake_link(p_principal, p_app, p_version, p_digest);
  if link is null then return null; end if;
  if link->>'state' <> 'linked' then return response || '{"state":"connect"}'::jsonb; end if;
  if link->>'readiness' = 'pending' then return response || '{"state":"waiting"}'::jsonb; end if;
  if link->>'intake_initiation_id' is null then return null; end if;
  return response || jsonb_build_object('state', 'ready', 'initiation_id', link->>'intake_initiation_id');
end;
$$;

-- Share-lock the disclosure rows so a concurrent withdrawal serializes with
-- issuance, verification, attestation and redemption.
create function atum_private.app_intake_current(
  p_principal uuid, p_app uuid, p_version uuid, p_digest text
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  link jsonb;
  accepted_at timestamptz;
begin
  link := atum_private.app_intake_link(p_principal, p_app, p_version, p_digest);
  if link->>'intake_initiation_id' is null then return null; end if;

  select c.accepted_at into accepted_at
    from atum_private.app_bots b join atum_private.app_bot_consents c on c.app_id = b.app_id
    where b.app_id = p_app and c.principal = p_principal and c.revoked_at is null
      and c.disclosure_version = b.disclosure_version
      and atum_private.app_bot_start_availability(p_principal, b.slug)->>'state' = 'available'
    for share of b, c nowait;
  if not found then return null; end if;

  return link || jsonb_build_object('consent_at', accepted_at);
end;
$$;

create function atum.app_bot_intake_issue(
  p_principal uuid, p_app uuid, p_version uuid, p_digest text, p_origin text, p_initiation uuid, p_locale text
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  link jsonb;
  session atum_private.app_intake_sessions;
  issued timestamptz;
begin
  link := atum_private.app_intake_current(p_principal, p_app, p_version, p_digest);
  if link is null or (link->>'intake_initiation_id')::uuid is distinct from p_initiation then return null; end if;
  -- Serialize same-owner issuance, including when no retry row exists yet.
  if not pg_try_advisory_xact_lock(atum_private.app_owner_lock_key('intake', p_app, null, p_principal)) then
    raise lock_not_available using message = 'app_intake_busy';
  end if;

  select * into session from atum_private.app_intake_sessions s
    where s.principal = p_principal and s.app_id = p_app and s.initiation_id = p_initiation and s.locale = p_locale
    for update nowait;
  issued := date_trunc('milliseconds', clock_timestamp());
  if found and session.app_version_id = p_version and session.origin = p_origin
    and session.installation_id = (link->>'installation_id')::uuid
    and session.link_epoch = (link->>'link_epoch')::integer
    and session.consent_at = (link->>'consent_at')::timestamptz then
    if session.expires_at <= issued then
      update atum_private.app_intake_sessions
        set token = atum_private.app_intake_random(), issued_at = issued, expires_at = issued + interval '5 minutes'
        where id = session.id returning * into session;
    end if;
  else
    delete from atum_private.app_intake_sessions where id = session.id;
    insert into atum_private.app_intake_sessions
      (principal, app_id, app_version_id, initiation_id, installation_id, link_epoch,
       consent_at, origin, locale, token, issued_at, expires_at)
    values
      (p_principal, p_app, p_version, p_initiation, (link->>'installation_id')::uuid,
       (link->>'link_epoch')::integer, (link->>'consent_at')::timestamptz, p_origin,
       p_locale, atum_private.app_intake_random(), issued, issued + interval '5 minutes')
    returning * into session;
  end if;

  return jsonb_build_object('profile', 'atum.app-intake-direct/1',
    'binding', atum_private.app_intake_binding(session), 'origin', session.origin,
    'token', session.token, 'issued_at', session.issued_at, 'expires_at', session.expires_at);
end;
$$;

-- The Shell derives the app and credential ID through app-launch's database
-- credential authentication. Recheck the credential here under the same
-- transaction as the session verification or mutation.
create function atum.app_bot_intake_provider(
  p_app uuid, p_credential uuid, p_version uuid, p_digest text, p_origin text,
  p_token_hash text, p_attest boolean
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  owner_id uuid;
  session atum_private.app_intake_sessions;
  link jsonb;
begin
  -- Read the owner without locking the session. Validate current authority
  -- before locking the session and repeat the token lookup under that lock.
  select s.principal into owner_id from atum_private.app_intake_sessions s
    where s.token_hash = p_token_hash and s.app_id = p_app and s.app_version_id = p_version
      and s.origin = p_origin and s.expires_at > clock_timestamp();
  if not found then return null; end if;

  link := atum_private.app_intake_current(owner_id, p_app, p_version, p_digest);
  if link is null then return null; end if;
  perform 1 from atum.app_service_credentials c
    where c.id = p_credential and c.app_id = p_app and c.direction = 'app_to_platform'
      and 'launch.redeem' = any(c.scopes) and c.revoked_at is null and c.not_before <= clock_timestamp()
      and (c.expires_at is null or c.expires_at > clock_timestamp())
    for share nowait;
  if not found then return null; end if;

  select * into session from atum_private.app_intake_sessions s
    where s.token_hash = p_token_hash and s.app_id = p_app and s.app_version_id = p_version
      and s.principal = owner_id and s.origin = p_origin and s.expires_at > clock_timestamp()
    for update nowait;
  if not found or session.expires_at <= clock_timestamp()
    or session.initiation_id <> (link->>'intake_initiation_id')::uuid
    or session.installation_id <> (link->>'installation_id')::uuid
    or session.link_epoch <> (link->>'link_epoch')::integer
    or session.consent_at <> (link->>'consent_at')::timestamptz then
    return null;
  end if;

  if p_attest then
    if session.receipt is null or session.receipt_expires_at <= clock_timestamp() then
      update atum_private.app_intake_sessions
        set receipt = atum_private.app_intake_random(), receipt_expires_at = clock_timestamp() + interval '30 minutes'
        where id = session.id returning * into session;
    end if;
    return jsonb_build_object('profile', 'atum.app-intake-direct/1',
      'binding', atum_private.app_intake_binding(session), 'receipt', session.receipt);
  end if;

  return jsonb_build_object('profile', 'atum.app-intake-direct/1',
    'binding', atum_private.app_intake_binding(session), 'origin', session.origin, 'locale', session.locale,
    'installation_id', session.installation_id, 'pairwise_subject', link->>'pairwise_subject',
    'expires_at', session.expires_at);
end;
$$;

create function atum.app_bot_intake_redeem(
  p_principal uuid, p_app uuid, p_version uuid, p_digest text, p_origin text,
  p_initiation uuid, p_epoch integer, p_session uuid, p_receipt_hash text
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  session atum_private.app_intake_sessions;
  link jsonb;
  canonical_room text;
begin
  link := atum_private.app_intake_current(p_principal, p_app, p_version, p_digest);
  if link is null or (link->>'intake_initiation_id')::uuid is distinct from p_initiation then return null; end if;

  select * into session from atum_private.app_intake_sessions s
    where s.id = p_session and s.principal = p_principal and s.app_id = p_app
      and s.app_version_id = p_version and s.origin = p_origin and s.initiation_id = p_initiation
      and s.link_epoch = p_epoch and s.receipt_expires_at > clock_timestamp()
      and encode(extensions.digest(s.receipt, 'sha256'), 'hex') = p_receipt_hash
    for update nowait;
  if not found or session.receipt_expires_at <= clock_timestamp()
    or session.installation_id <> (link->>'installation_id')::uuid
    or session.link_epoch <> (link->>'link_epoch')::integer
    or session.consent_at <> (link->>'consent_at')::timestamptz then
    return null;
  end if;

  if session.room_id is null then
    select r.room_id into canonical_room from atum_private.canonical_rooms r
      where r.owner = p_principal and r.app_id = p_app for share;
    if not found then return jsonb_build_object('error', 'room_pending'); end if;
    update atum_private.app_intake_sessions set room_id = canonical_room where id = p_session
      returning * into session;
  end if;
  return jsonb_build_object('profile', 'atum.app-intake-direct/1',
    'binding', atum_private.app_intake_binding(session), 'room_id', session.room_id);
end;
$$;

create function atum.prune_app_intake_sessions()
returns integer language sql volatile security definer set search_path = pg_catalog, pg_temp as $$
  with doomed as (
    select id from atum_private.app_intake_sessions
    where greatest(receipt_expires_at, expires_at) <= statement_timestamp() - interval '30 minutes'
    order by greatest(receipt_expires_at, expires_at), id limit 500 for update skip locked
  ), removed as (
    delete from atum_private.app_intake_sessions s using doomed where s.id = doomed.id returning 1
  )
  select count(*)::integer from removed;
$$;

revoke all on function atum_private.app_intake_random(),
  atum_private.app_intake_binding(atum_private.app_intake_sessions),
  atum_private.app_intake_link(uuid, uuid, uuid, text),
  atum_private.app_intake_current(uuid, uuid, uuid, text)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
revoke all on function atum.app_bot_intake_setup(uuid, uuid, uuid, text),
  atum.app_bot_intake_issue(uuid, uuid, uuid, text, text, uuid, text),
  atum.app_bot_intake_provider(uuid, uuid, uuid, text, text, text, boolean),
  atum.app_bot_intake_redeem(uuid, uuid, uuid, text, text, uuid, integer, uuid, text),
  atum.prune_app_intake_sessions()
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.app_bot_intake_setup(uuid, uuid, uuid, text),
  atum.app_bot_intake_issue(uuid, uuid, uuid, text, text, uuid, text),
  atum.app_bot_intake_provider(uuid, uuid, uuid, text, text, text, boolean),
  atum.app_bot_intake_redeem(uuid, uuid, uuid, text, text, uuid, integer, uuid, text),
  atum.prune_app_intake_sessions() to service_role;

commit;
