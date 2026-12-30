-- atum.claims/1 provisional server state. A claim is a short-lived, single-use
-- invitation to link one app-local account that the app has already
-- authenticated. It is not an identity credential: it cannot create, reserve,
-- discover, authenticate, or merge an Atum account by itself.
--
-- Nothing here stores a raw claim token, an app-local identifier, contact data,
-- or an upstream subject. Tokens are persisted as a salted-by-entropy SHA-256
-- digest only; the app-side account reference is the app's own 32-byte
-- pseudonym (`external_account_ref`), reusing the shape already pinned by
-- atum.app_account_links.
--
-- Redemption reuses the 0047 membership-gated identity spine, so a claim can
-- never mint a link for an inactive member and can never bypass the pairwise
-- subject minted by 0027.

-- Exact registered return-URI allowlist. Open-redirect defence is an exact
-- string match per app version: no wildcard, subdomain, prefix, or suffix rule.
create table atum.app_claim_return_uris (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  app_version_id uuid not null,
  return_uri text not null
    check (
      char_length(return_uri) between 8 and 2048
      and return_uri ~ '^https://[^?#]+(\?[^#]*)?$'
      and return_uri !~ '[[:space:]]'
    ),
  created_at timestamptz not null default now(),
  unique (app_version_id, return_uri),
  constraint app_claim_return_uris_version_binding_fk
    foreign key (app_version_id, app_id)
    references atum.app_versions (id, app_id) on delete restrict
);

create index app_claim_return_uris_app_idx
  on atum.app_claim_return_uris (app_id, app_version_id);

alter table atum.app_claim_return_uris enable row level security;
revoke all on atum.app_claim_return_uris from public, anon, authenticated, service_role;

create table atum.app_claims (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  app_version_id uuid not null,
  external_account_ref text not null
    check (external_account_ref ~ '^[A-Za-z0-9_-]{43}$'),
  -- SHA-256 of the raw 256-bit token. The raw token is returned exactly once,
  -- from the creating call, and is never recoverable from this row.
  token_hash text not null unique
    check (token_hash = lower(token_hash) and token_hash ~ '^[0-9a-f]{64}$'),
  return_uri text not null,
  request_digest text not null
    check (request_digest = lower(request_digest) and request_digest ~ '^[0-9a-f]{64}$'),
  status text not null default 'pending'
    check (status in ('pending', 'redeemed', 'expired', 'revoked', 'superseded')),
  expires_at timestamptz not null,
  redeemed_user_id uuid references auth.users (id) on delete restrict,
  installation_id uuid,
  link_id uuid,
  pairwise_subject text
    check (pairwise_subject is null or pairwise_subject ~ '^ps_[A-Za-z0-9_-]{43}$'),
  redeemed_at timestamptz,
  revoked_at timestamptz,
  revocation_reason text
    check (
      revocation_reason is null
      or revocation_reason in ('user_cancelled', 'account_closed', 'suspected_compromise')
    ),
  expired_at timestamptz,
  superseded_at timestamptz,
  superseded_by_claim_id uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, app_id),
  check (superseded_by_claim_id is null or superseded_by_claim_id <> id),
  check (
    (status = 'pending'
      and redeemed_user_id is null and installation_id is null and link_id is null
      and pairwise_subject is null and redeemed_at is null and revoked_at is null
      and revocation_reason is null and expired_at is null
      and superseded_at is null and superseded_by_claim_id is null)
    or (status = 'redeemed'
      and redeemed_user_id is not null and installation_id is not null
      and link_id is not null and pairwise_subject is not null
      and redeemed_at is not null and revoked_at is null and revocation_reason is null
      and expired_at is null and superseded_at is null and superseded_by_claim_id is null)
    or (status = 'revoked'
      and revoked_at is not null and revocation_reason is not null
      and redeemed_at is null and expired_at is null and superseded_at is null)
    or (status = 'expired'
      and expired_at is not null and redeemed_at is null and revoked_at is null
      and superseded_at is null)
    or (status = 'superseded'
      and superseded_at is not null and superseded_by_claim_id is not null
      and redeemed_at is null and revoked_at is null and expired_at is null)
  ),
  constraint app_claims_version_binding_fk
    foreign key (app_version_id, app_id)
    references atum.app_versions (id, app_id) on delete restrict,
  constraint app_claims_superseded_same_app_fk
    foreign key (superseded_by_claim_id, app_id)
    references atum.app_claims (id, app_id) on delete restrict
    deferrable initially immediate,
  constraint app_claims_link_binding_fk
    foreign key (link_id, app_id)
    references atum.app_account_links (id, app_id) on delete restrict
);

-- At most one live pending claim per app and app-local account. Replacement,
-- expiry, redemption, and revocation all race under the same advisory lock.
create unique index app_claims_live_pending_key
  on atum.app_claims (app_id, external_account_ref)
  where status = 'pending';

create index app_claims_expiry_sweep_idx
  on atum.app_claims (expires_at, id)
  where status = 'pending';

create index app_claims_app_state_idx
  on atum.app_claims (app_id, status, created_at, id);

create trigger app_claims_set_updated_at
  before update on atum.app_claims
  for each row execute function atum.set_updated_at();

alter table atum.app_claims enable row level security;
revoke all on atum.app_claims from public, anon, authenticated, service_role;

-- Idempotency is scoped to the authenticated app version and the operation, so
-- a key can never be replayed across claim.create, claim.redeem, or
-- claim.revoke. `result` holds the exact original wire body to replay.
create table atum.app_claim_idempotency (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  app_version_id uuid not null,
  operation text not null
    check (operation in ('claim.create', 'claim.redeem', 'claim.revoke')),
  idempotency_key text not null
    check (
      char_length(idempotency_key) between 8 and 200
      and idempotency_key ~ '^[A-Za-z0-9][A-Za-z0-9._:-]*$'
    ),
  request_digest text not null
    check (request_digest = lower(request_digest) and request_digest ~ '^[0-9a-f]{64}$'),
  claim_id uuid not null,
  result jsonb not null,
  created_at timestamptz not null default now(),
  unique (app_version_id, operation, idempotency_key),
  constraint app_claim_idempotency_claim_binding_fk
    foreign key (claim_id, app_id)
    references atum.app_claims (id, app_id) on delete restrict
);

alter table atum.app_claim_idempotency enable row level security;
revoke all on atum.app_claim_idempotency from public, anon, authenticated, service_role;

-- Transactional lifecycle outbox. Redemption commits without ever calling the
-- app synchronously; an app outage can therefore never roll back a committed
-- link. `event_id` is stable across every delivery retry.
create table atum.app_claim_lifecycle_outbox (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null unique default gen_random_uuid(),
  claim_id uuid not null,
  app_id uuid not null references atum.apps (id) on delete restrict,
  app_version_id uuid not null,
  event_type text not null default 'claim.redeemed'
    check (event_type = 'claim.redeemed'),
  payload jsonb not null,
  occurred_at timestamptz not null default now(),
  attempts smallint not null default 0 check (attempts between 0 and 64),
  next_attempt_at timestamptz not null default now(),
  delivered_at timestamptz,
  last_error_code text check (last_error_code is null or char_length(last_error_code) between 1 and 64),
  created_at timestamptz not null default now(),
  unique (claim_id, event_type),
  constraint app_claim_outbox_claim_binding_fk
    foreign key (claim_id, app_id)
    references atum.app_claims (id, app_id) on delete restrict
);

create index app_claim_lifecycle_outbox_pending_idx
  on atum.app_claim_lifecycle_outbox (next_attempt_at, id)
  where delivered_at is null;

alter table atum.app_claim_lifecycle_outbox enable row level security;
revoke all on atum.app_claim_lifecycle_outbox from public, anon, authenticated, service_role;

-- Shared expiry observation. Every operation that selects a transition first
-- terminalizes a pending claim whose server-authoritative TTL has passed, so
-- "expired" never depends on the sweeper having run.
create function atum_private.observe_app_claim_expiry(target_claim_id uuid)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  current_status text;
  current_expiry timestamptz;
begin
  select claim.status, claim.expires_at into current_status, current_expiry
  from atum.app_claims claim
  where claim.id = target_claim_id
  for update;
  if current_status is null then return null; end if;
  if current_status <> 'pending' then return current_status; end if;
  if current_expiry > clock_timestamp() then return 'pending'; end if;
  update atum.app_claims claim
  set status = 'expired', expired_at = clock_timestamp()
  where claim.id = target_claim_id;
  return 'expired';
end;
$$;

create function atum_private.create_app_claim(
  target_app_id uuid,
  target_app_version_id uuid,
  candidate_external_account_ref text,
  stable_idempotency_key text,
  requested_ttl_seconds integer,
  candidate_return_uri text,
  candidate_token_hash text,
  canonical_request_digest text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  replay atum.app_claim_idempotency%rowtype;
  live atum.app_claims%rowtype;
  live_status text;
  new_claim_id uuid;
  created atum.app_claims%rowtype;
begin
  if target_app_id is null or target_app_version_id is null
     or candidate_external_account_ref is null
     or candidate_external_account_ref !~ '^[A-Za-z0-9_-]{43}$'
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 8 and 200
     or stable_idempotency_key !~ '^[A-Za-z0-9][A-Za-z0-9._:-]*$'
     or requested_ttl_seconds is null
     or requested_ttl_seconds not between 60 and 900
     or candidate_return_uri is null
     or candidate_token_hash is null or candidate_token_hash !~ '^[0-9a-f]{64}$'
     or canonical_request_digest is null or canonical_request_digest !~ '^[0-9a-f]{64}$' then
    raise exception 'claim_invalid_request' using errcode = '22023';
  end if;

  if not exists (
    select 1 from atum.apps app
    where app.id = target_app_id and app.status = 'active'
    for share of app
  ) then
    raise exception 'claim_app_disabled' using errcode = '42501';
  end if;
  if not exists (
    select 1 from atum.app_versions version_entry
    where version_entry.id = target_app_version_id
      and version_entry.app_id = target_app_id
      and version_entry.status = 'approved'
      and version_entry.conformance_status = 'passed'
    for share of version_entry
  ) then
    raise exception 'claim_app_disabled' using errcode = '42501';
  end if;
  if not exists (
    select 1 from atum.app_claim_return_uris allowed
    where allowed.app_version_id = target_app_version_id
      and allowed.return_uri = candidate_return_uri
  ) then
    raise exception 'claim_return_uri_not_allowed' using errcode = '22023';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.claim:' || target_app_id::text || ':' || candidate_external_account_ref, 0
  ));

  select * into replay from atum.app_claim_idempotency entry
  where entry.app_version_id = target_app_version_id
    and entry.operation = 'claim.create'
    and entry.idempotency_key = stable_idempotency_key;
  if replay.id is not null then
    if replay.request_digest <> canonical_request_digest then
      raise exception 'claim_idempotency_conflict' using errcode = '23505';
    end if;
    return pg_catalog.jsonb_build_object(
      'claim_id', replay.claim_id,
      'expires_at', replay.result ->> 'expires_at',
      'replay', true
    );
  end if;

  -- Terminalize any predecessor *before* the replacement exists, so the
  -- one-live-pending-claim index is never momentarily violated and no observer
  -- can ever see two live claims for the same app account. The self-reference
  -- to the not-yet-inserted replacement is deferred to commit.
  new_claim_id := pg_catalog.gen_random_uuid();
  select * into live from atum.app_claims claim
  where claim.app_id = target_app_id
    and claim.external_account_ref = candidate_external_account_ref
    and claim.status = 'pending'
  for update;
  if live.id is not null then
    live_status := atum_private.observe_app_claim_expiry(live.id);
    if live_status = 'pending' then
      set constraints atum.app_claims_superseded_same_app_fk deferred;
      update atum.app_claims claim
      set status = 'superseded', superseded_at = clock_timestamp(),
          superseded_by_claim_id = new_claim_id
      where claim.id = live.id;
    end if;
  end if;

  insert into atum.app_claims (
    id, app_id, app_version_id, external_account_ref, token_hash,
    return_uri, request_digest, status, expires_at
  ) values (
    new_claim_id, target_app_id, target_app_version_id, candidate_external_account_ref,
    candidate_token_hash, candidate_return_uri, canonical_request_digest,
    'pending', clock_timestamp() + make_interval(secs => requested_ttl_seconds)
  ) returning * into created;

  insert into atum.app_claim_idempotency (
    app_id, app_version_id, operation, idempotency_key,
    request_digest, claim_id, result
  ) values (
    target_app_id, target_app_version_id, 'claim.create', stable_idempotency_key,
    canonical_request_digest, created.id,
    pg_catalog.jsonb_build_object('claim_id', created.id, 'expires_at', created.expires_at)
  );

  return pg_catalog.jsonb_build_object(
    'claim_id', created.id, 'expires_at', created.expires_at, 'replay', false
  );
end;
$$;

-- Pre-authentication inspection. Only a live pending claim resolves; every
-- unknown, malformed, expired, revoked, superseded, or already-redeemed token
-- returns null so the caller can collapse them into one response class.
create function atum_private.inspect_app_claim(candidate_token_hash text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  claim atum.app_claims%rowtype;
  observed text;
  app atum.apps%rowtype;
begin
  if candidate_token_hash is null or candidate_token_hash !~ '^[0-9a-f]{64}$' then
    return null;
  end if;
  select * into claim from atum.app_claims entry
  where entry.token_hash = candidate_token_hash;
  if claim.id is null then return null; end if;
  observed := atum_private.observe_app_claim_expiry(claim.id);
  if observed is distinct from 'pending' then return null; end if;
  select * into app from atum.apps entry where entry.id = claim.app_id;
  if app.id is null or app.status <> 'active' then return null; end if;
  return pg_catalog.jsonb_build_object(
    'claim_id', claim.id,
    'expires_at', claim.expires_at,
    'app_slug', app.slug,
    'app_display_name', app.display_name
  );
end;
$$;

create function atum_private.redeem_app_claim(
  target_claim_id uuid,
  target_user_id uuid,
  stable_idempotency_key text,
  canonical_request_digest text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  claim atum.app_claims%rowtype;
  observed text;
  replay atum.app_claim_idempotency%rowtype;
  target_membership_id uuid;
  identity record;
  linked jsonb;
  target_link_id uuid;
  linked_subject text;
  redeemed atum.app_claims%rowtype;
  result jsonb;
begin
  if target_claim_id is null or target_user_id is null
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 8 and 200
     or stable_idempotency_key !~ '^[A-Za-z0-9][A-Za-z0-9._:-]*$'
     or canonical_request_digest is null
     or canonical_request_digest !~ '^[0-9a-f]{64}$' then
    raise exception 'claim_invalid_request' using errcode = '22023';
  end if;

  -- Membership is checked before any claim state is disclosed so an inactive
  -- member can never distinguish a live claim from an unknown one.
  target_membership_id := atum_private.require_active_account_membership(target_user_id);

  select * into claim from atum.app_claims entry where entry.id = target_claim_id;
  if claim.id is null then
    raise exception 'claim_not_found' using errcode = 'P0002';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.claim:' || claim.app_id::text || ':' || claim.external_account_ref, 0
  ));
  observed := atum_private.observe_app_claim_expiry(claim.id);
  select * into claim from atum.app_claims entry where entry.id = target_claim_id;

  if observed = 'redeemed' then
    -- Same-user replay returns the original body. Another user learns only
    -- that the claim is spent, never who spent it.
    if claim.redeemed_user_id <> target_user_id then
      raise exception 'claim_already_redeemed' using errcode = '23505';
    end if;
    select * into replay from atum.app_claim_idempotency entry
    where entry.claim_id = claim.id and entry.operation = 'claim.redeem';
    if replay.id is not null and replay.request_digest <> canonical_request_digest then
      raise exception 'claim_idempotency_conflict' using errcode = '23505';
    end if;
    return pg_catalog.jsonb_build_object(
      'claim_id', claim.id,
      'installation_id', claim.installation_id,
      'link_id', claim.link_id,
      'pairwise_subject', claim.pairwise_subject,
      'redeemed_at', claim.redeemed_at,
      'replay', true
    );
  end if;
  if observed = 'expired' then raise exception 'claim_expired' using errcode = '55000'; end if;
  if observed = 'revoked' then raise exception 'claim_revoked' using errcode = '55000'; end if;
  if observed = 'superseded' then raise exception 'claim_superseded' using errcode = '55000'; end if;
  if observed is distinct from 'pending' then
    raise exception 'claim_not_pending' using errcode = '55000';
  end if;

  select * into replay from atum.app_claim_idempotency entry
  where entry.app_version_id = claim.app_version_id
    and entry.operation = 'claim.redeem'
    and entry.idempotency_key = stable_idempotency_key;
  if replay.id is not null then
    raise exception 'claim_idempotency_conflict' using errcode = '23505';
  end if;

  select * into identity
  from atum_private.resolve_or_create_active_app_installation(claim.app_id, target_user_id);
  if identity.installation_id is null then
    raise exception 'claim_identity_unavailable' using errcode = '55000';
  end if;

  -- One effect per claim: the link idempotency key is derived from the claim,
  -- so a lifecycle retry or a redeem race can never mint a second link.
  linked := atum_private.establish_active_app_account_link(
    claim.app_id, target_user_id, identity.installation_id,
    identity.subject_token, claim.app_version_id,
    claim.external_account_ref, 'claim:' || claim.id::text
  );
  target_link_id := (linked ->> 'link_id')::uuid;
  linked_subject := linked ->> 'subject';
  if target_link_id is null or linked_subject is null then
    raise exception 'claim_link_result_invalid' using errcode = '55000';
  end if;

  update atum.app_claims entry
  set status = 'redeemed', redeemed_user_id = target_user_id,
      installation_id = identity.installation_id, link_id = target_link_id,
      pairwise_subject = linked_subject, redeemed_at = clock_timestamp()
  where entry.id = claim.id
  returning * into redeemed;

  -- A match candidate is an optional precursor, not a precondition. When one
  -- exists it converges to the same terminal state as the direct claim path.
  update atum.app_match_candidates candidate
  set status = 'linked', link_id = target_link_id,
      linked_at = coalesce(candidate.linked_at, clock_timestamp())
  where candidate.membership_id = target_membership_id
    and candidate.app_id = claim.app_id
    and candidate.status in ('matched', 'dismissed', 'linked');

  result := pg_catalog.jsonb_build_object(
    'claim_id', redeemed.id,
    'installation_id', redeemed.installation_id,
    'link_id', redeemed.link_id,
    'pairwise_subject', redeemed.pairwise_subject,
    'redeemed_at', redeemed.redeemed_at,
    'replay', false
  );

  insert into atum.app_claim_idempotency (
    app_id, app_version_id, operation, idempotency_key,
    request_digest, claim_id, result
  ) values (
    redeemed.app_id, redeemed.app_version_id, 'claim.redeem', stable_idempotency_key,
    canonical_request_digest, redeemed.id, result
  );

  -- Never call the app synchronously. The outbox row is the only notification
  -- path and carries no Atum user id, email, phone, or raw app identifier.
  insert into atum.app_claim_lifecycle_outbox (
    claim_id, app_id, app_version_id, event_type, payload, occurred_at
  ) values (
    redeemed.id, redeemed.app_id, redeemed.app_version_id, 'claim.redeemed',
    pg_catalog.jsonb_build_object(
      'claim_id', redeemed.id,
      'installation_id', redeemed.installation_id,
      'pairwise_subject', redeemed.pairwise_subject,
      'external_account_ref_hash', redeemed.external_account_ref
    ),
    redeemed.redeemed_at
  )
  on conflict (claim_id, event_type) do nothing;

  return result;
end;
$$;

create function atum_private.revoke_app_claim(
  target_app_id uuid,
  target_app_version_id uuid,
  target_claim_id uuid,
  stable_idempotency_key text,
  canonical_request_digest text,
  candidate_reason text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  claim atum.app_claims%rowtype;
  observed text;
  replay atum.app_claim_idempotency%rowtype;
  revoked atum.app_claims%rowtype;
  result jsonb;
begin
  if target_app_id is null or target_app_version_id is null or target_claim_id is null
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 8 and 200
     or stable_idempotency_key !~ '^[A-Za-z0-9][A-Za-z0-9._:-]*$'
     or canonical_request_digest is null
     or canonical_request_digest !~ '^[0-9a-f]{64}$'
     or candidate_reason is null
     or candidate_reason not in ('user_cancelled', 'account_closed', 'suspected_compromise') then
    raise exception 'claim_invalid_request' using errcode = '22023';
  end if;

  select * into claim from atum.app_claims entry
  where entry.id = target_claim_id and entry.app_id = target_app_id;
  if claim.id is null then
    raise exception 'claim_not_found' using errcode = 'P0002';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.claim:' || claim.app_id::text || ':' || claim.external_account_ref, 0
  ));

  select * into replay from atum.app_claim_idempotency entry
  where entry.app_version_id = target_app_version_id
    and entry.operation = 'claim.revoke'
    and entry.idempotency_key = stable_idempotency_key;
  if replay.id is not null then
    if replay.request_digest <> canonical_request_digest then
      raise exception 'claim_idempotency_conflict' using errcode = '23505';
    end if;
    return replay.result;
  end if;

  observed := atum_private.observe_app_claim_expiry(claim.id);
  if observed = 'redeemed' then raise exception 'claim_already_redeemed' using errcode = '23505'; end if;
  if observed = 'expired' then raise exception 'claim_expired' using errcode = '55000'; end if;
  if observed = 'revoked' then raise exception 'claim_revoked' using errcode = '55000'; end if;
  if observed = 'superseded' then raise exception 'claim_superseded' using errcode = '55000'; end if;
  if observed is distinct from 'pending' then
    raise exception 'claim_not_pending' using errcode = '55000';
  end if;

  update atum.app_claims entry
  set status = 'revoked', revoked_at = clock_timestamp(), revocation_reason = candidate_reason
  where entry.id = claim.id
  returning * into revoked;

  result := pg_catalog.jsonb_build_object('claim_id', revoked.id, 'revoked_at', revoked.revoked_at);
  insert into atum.app_claim_idempotency (
    app_id, app_version_id, operation, idempotency_key,
    request_digest, claim_id, result
  ) values (
    revoked.app_id, target_app_version_id, 'claim.revoke', stable_idempotency_key,
    canonical_request_digest, revoked.id, result
  );
  return result;
end;
$$;

-- Bounded sweeper. Expiry is already observed synchronously on every read, so
-- this only keeps the pending backlog from growing without bound.
create function atum_private.expire_app_claims(bounded_limit integer default 200)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  swept integer;
begin
  if bounded_limit is null or bounded_limit not between 1 and 1000 then
    raise exception 'claim_invalid_request' using errcode = '22023';
  end if;
  with due as (
    select claim.id from atum.app_claims claim
    where claim.status = 'pending' and claim.expires_at <= clock_timestamp()
    order by claim.expires_at, claim.id
    limit bounded_limit
    for update skip locked
  )
  update atum.app_claims claim
  set status = 'expired', expired_at = clock_timestamp()
  from due
  where claim.id = due.id;
  get diagnostics swept = row_count;
  return swept;
end;
$$;

-- Read-side projection of a settled link. Dispatch and turn assembly need the
-- app-scoped pairwise subject, never the raw app account reference, so this
-- returns the subject/installation pair and nothing else.
create function atum_private.linked_app_subject(
  target_user_id uuid,
  target_app_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  resolved record;
begin
  if target_user_id is null or target_app_id is null then return null; end if;
  select subject.subject_token as subject_token,
         link.installation_id as installation_id,
         link.id as link_id
  into resolved
  from atum.app_account_links link
  join atum.app_subjects subject on subject.id = link.subject_id
  join atum.app_installations installation on installation.id = link.installation_id
  where link.app_id = target_app_id
    and link.authority_state = 'active'
    and subject.app_id = target_app_id
    and subject.user_id = target_user_id
    and subject.status = 'active'
    and subject.is_primary
    and installation.user_id = target_user_id
    and installation.status = 'active';
  if resolved.subject_token is null then return null; end if;
  return pg_catalog.jsonb_build_object(
    'subject_id', resolved.subject_token,
    'installation_id', resolved.installation_id,
    'link_id', resolved.link_id
  );
end;
$$;

create function atum.create_app_claim(
  target_app_id uuid,
  target_app_version_id uuid,
  candidate_external_account_ref text,
  stable_idempotency_key text,
  requested_ttl_seconds integer,
  candidate_return_uri text,
  candidate_token_hash text,
  canonical_request_digest text
)
returns jsonb language sql security invoker set search_path = ''
as $$ select atum_private.create_app_claim(
  target_app_id, target_app_version_id, candidate_external_account_ref,
  stable_idempotency_key, requested_ttl_seconds, candidate_return_uri,
  candidate_token_hash, canonical_request_digest
); $$;

create function atum.inspect_app_claim(candidate_token_hash text)
returns jsonb language sql security invoker set search_path = ''
as $$ select atum_private.inspect_app_claim(candidate_token_hash); $$;

create function atum.redeem_app_claim(
  target_claim_id uuid,
  target_user_id uuid,
  stable_idempotency_key text,
  canonical_request_digest text
)
returns jsonb language sql security invoker set search_path = ''
as $$ select atum_private.redeem_app_claim(
  target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest
); $$;

create function atum.revoke_app_claim(
  target_app_id uuid,
  target_app_version_id uuid,
  target_claim_id uuid,
  stable_idempotency_key text,
  canonical_request_digest text,
  candidate_reason text
)
returns jsonb language sql security invoker set search_path = ''
as $$ select atum_private.revoke_app_claim(
  target_app_id, target_app_version_id, target_claim_id,
  stable_idempotency_key, canonical_request_digest, candidate_reason
); $$;

create function atum.expire_app_claims(bounded_limit integer default 200)
returns integer language sql security invoker set search_path = ''
as $$ select atum_private.expire_app_claims(bounded_limit); $$;

create function atum.linked_app_subject(target_user_id uuid, target_app_id uuid)
returns jsonb language sql security invoker set search_path = ''
as $$ select atum_private.linked_app_subject(target_user_id, target_app_id); $$;

revoke all on function atum_private.observe_app_claim_expiry(uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.create_app_claim(uuid,uuid,text,text,integer,text,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.inspect_app_claim(text)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.redeem_app_claim(uuid,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.revoke_app_claim(uuid,uuid,uuid,text,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.expire_app_claims(integer)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.linked_app_subject(uuid,uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum.create_app_claim(uuid,uuid,text,text,integer,text,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.inspect_app_claim(text)
  from public, anon, authenticated, service_role;
revoke all on function atum.redeem_app_claim(uuid,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.revoke_app_claim(uuid,uuid,uuid,text,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.expire_app_claims(integer)
  from public, anon, authenticated, service_role;
revoke all on function atum.linked_app_subject(uuid,uuid)
  from public, anon, authenticated, service_role;

grant execute on function atum_private.create_app_claim(uuid,uuid,text,text,integer,text,text,text)
  to service_role;
grant execute on function atum_private.inspect_app_claim(text) to service_role;
grant execute on function atum_private.redeem_app_claim(uuid,uuid,text,text) to service_role;
grant execute on function atum_private.revoke_app_claim(uuid,uuid,uuid,text,text,text) to service_role;
grant execute on function atum_private.expire_app_claims(integer) to service_role;
grant execute on function atum_private.linked_app_subject(uuid,uuid) to service_role;
grant execute on function atum.create_app_claim(uuid,uuid,text,text,integer,text,text,text)
  to service_role;
grant execute on function atum.inspect_app_claim(text) to service_role;
grant execute on function atum.redeem_app_claim(uuid,uuid,text,text) to service_role;
grant execute on function atum.revoke_app_claim(uuid,uuid,uuid,text,text,text) to service_role;
grant execute on function atum.expire_app_claims(integer) to service_role;
grant execute on function atum.linked_app_subject(uuid,uuid) to service_role;

do $$
begin
  if exists (select 1 from atum.app_claims) then
    raise exception 'app_claims_must_start_empty';
  end if;
  if exists (select 1 from atum.app_claim_return_uris) then
    raise exception 'app_claim_return_uris_must_start_empty';
  end if;
  if exists (select 1 from atum.app_claim_lifecycle_outbox) then
    raise exception 'app_claim_lifecycle_outbox_must_start_empty';
  end if;
end;
$$;
