-- Bind an app-link redemption to the Atum account that initiated it. The
-- provider claim remains the sole authority that creates a durable link; this
-- ticket is a short-lived, fail-only precondition against browser account swap.

alter table atum.apps
  add column link_initiation_policy text not null default 'optional'
  check (link_initiation_policy in ('optional', 'required'));

create table atum.app_link_initiations (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  app_id uuid not null references atum.apps (id) on delete cascade,
  origin text not null check (origin in ('desktop', 'browser')),
  ticket_hash text unique check (ticket_hash is null or ticket_hash ~ '^[0-9a-f]{64}$'),
  state text not null check (state in ('issued', 'bound', 'consumed', 'expired', 'superseded', 'cancelled')),
  issued_at timestamptz not null default clock_timestamp(),
  ticket_expires_at timestamptz not null,
  binding_ttl_seconds integer not null check (binding_ttl_seconds between 300 and 3600),
  bound_at timestamptz,
  binding_expires_at timestamptz,
  consumed_at timestamptz,
  claim_id uuid,
  superseded_by_initiation_id uuid references atum.app_link_initiations (id),
  cancelled_at timestamptz,
  cancel_reason text,
  foreign key (claim_id, app_id) references atum.app_claims (id, app_id),
  check (ticket_expires_at > issued_at),
  check (
    (state = 'issued' and ticket_hash is not null and bound_at is null and binding_expires_at is null
      and consumed_at is null and claim_id is null and cancelled_at is null and cancel_reason is null)
    or (state = 'bound' and ticket_hash is null and bound_at is not null and binding_expires_at > bound_at
      and consumed_at is null and claim_id is null and cancelled_at is null and cancel_reason is null)
    or (state = 'consumed' and ticket_hash is null and bound_at is not null and binding_expires_at is not null
      and consumed_at is not null and claim_id is not null and cancelled_at is null and cancel_reason is null)
    or (state = 'expired' and ticket_hash is null and consumed_at is null and claim_id is null
      and cancelled_at is null and cancel_reason is null)
    or (state = 'superseded' and ticket_hash is null and consumed_at is null and claim_id is null
      and cancelled_at is null and cancel_reason is null)
    or (state = 'cancelled' and ticket_hash is null and consumed_at is null and claim_id is null
      and cancelled_at is not null and char_length(trim(cancel_reason)) between 1 and 100)
  )
);

create unique index app_link_initiations_live_user_app_key
  on atum.app_link_initiations (user_id, app_id)
  where state in ('issued', 'bound');
create index app_link_initiations_expiry_idx
  on atum.app_link_initiations (state, ticket_expires_at, binding_expires_at, id)
  where state in ('issued', 'bound');

alter table atum.app_link_initiations enable row level security;
revoke all on atum.app_link_initiations from public, anon, authenticated, service_role;

create function atum_private.observe_app_link_initiation_expiry(target_initiation_id uuid)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  initiation atum.app_link_initiations%rowtype;
begin
  select * into initiation from atum.app_link_initiations entry
  where entry.id = target_initiation_id for update;
  if initiation.id is null then return null; end if;
  if (initiation.state = 'issued' and initiation.ticket_expires_at <= clock_timestamp())
     or (initiation.state = 'bound' and initiation.binding_expires_at <= clock_timestamp()) then
    update atum.app_link_initiations entry
    set state = 'expired', ticket_hash = null
    where entry.id = initiation.id;
    return 'expired';
  end if;
  return initiation.state;
end;
$$;

create function atum_private.issue_app_link_initiation(
  target_user_id uuid,
  target_app_id uuid,
  candidate_origin text,
  candidate_ticket_hash text,
  ticket_ttl_seconds integer default 120,
  binding_ttl_seconds integer default 1800
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  new_id uuid := gen_random_uuid();
  app_slug text;
  verdict record;
  issued atum.app_link_initiations%rowtype;
begin
  if target_user_id is null or target_app_id is null
     or candidate_origin not in ('desktop', 'browser')
     or candidate_ticket_hash is null or candidate_ticket_hash !~ '^[0-9a-f]{64}$'
     or ticket_ttl_seconds not between 60 and 300
     or binding_ttl_seconds not between 300 and 3600 then
    raise exception 'link_initiation_invalid_request' using errcode = '22023';
  end if;
  perform atum_private.require_active_account_membership(target_user_id);
  select app.slug into app_slug from atum.apps app
  where app.id = target_app_id and app.status = 'active';
  if app_slug is null then
    raise exception 'link_initiation_app_unavailable' using errcode = '55000';
  end if;
  select * into verdict from atum.check_rate_limit(
    'app-link-start:' || target_user_id::text, 10, 600
  );
  if not verdict.allowed then
    raise exception 'link_initiation_rate_limited' using errcode = 'P0001';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.link-initiation:' || target_user_id::text || ':' || target_app_id::text, 0
  ));
  update atum.app_link_initiations entry
  set state = 'superseded', ticket_hash = null
  where entry.user_id = target_user_id and entry.app_id = target_app_id
    and entry.state in ('issued', 'bound');
  insert into atum.app_link_initiations (
    id, user_id, app_id, origin, ticket_hash, state, ticket_expires_at, binding_ttl_seconds
  ) values (
    new_id, target_user_id, target_app_id, candidate_origin,
    candidate_ticket_hash, 'issued', clock_timestamp() + make_interval(secs => ticket_ttl_seconds),
    binding_ttl_seconds
  ) returning * into issued;
  update atum.app_link_initiations entry
  set superseded_by_initiation_id = issued.id
  where entry.user_id = target_user_id and entry.app_id = target_app_id
    and entry.state = 'superseded' and entry.superseded_by_initiation_id is null
    and entry.id <> issued.id;
  return pg_catalog.jsonb_build_object(
    'initiation_id', issued.id,
    'ticket_expires_at', issued.ticket_expires_at,
    'binding_ttl_seconds', binding_ttl_seconds
  );
end;
$$;

create function atum_private.bind_app_link_initiation(candidate_ticket_hash text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  initiation atum.app_link_initiations%rowtype;
  app_slug text;
  verdict record;
begin
  if candidate_ticket_hash is null or candidate_ticket_hash !~ '^[0-9a-f]{64}$' then return null; end if;
  select * into initiation from atum.app_link_initiations entry
  where entry.ticket_hash = candidate_ticket_hash for update;
  if initiation.id is null then return null; end if;
  if atum_private.observe_app_link_initiation_expiry(initiation.id) is distinct from 'issued' then return null; end if;
  select app.slug into app_slug from atum.apps app
  where app.id = initiation.app_id and app.status = 'active';
  if app_slug is null then return null; end if;
  select * into verdict from atum.check_rate_limit('app-link-bind:' || app_slug, 300, 60);
  if not verdict.allowed then
    raise exception 'link_initiation_rate_limited' using errcode = 'P0001';
  end if;
  update atum.app_link_initiations entry
  set state = 'bound', ticket_hash = null, bound_at = clock_timestamp(),
      binding_expires_at = clock_timestamp() + make_interval(secs => initiation.binding_ttl_seconds)
  where entry.id = initiation.id and entry.state = 'issued'
  returning * into initiation;
  if initiation.id is null then return null; end if;
  return pg_catalog.jsonb_build_object(
    'initiation_id', initiation.id,
    'user_id', initiation.user_id,
    'app_id', initiation.app_id,
    'app_slug', app_slug,
    'binding_expires_at', initiation.binding_expires_at
  );
end;
$$;

create function atum_private.cancel_app_link_initiations(
  target_user_id uuid,
  target_app_id uuid default null,
  reason_code text default 'cancelled'
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare cancelled integer;
begin
  if target_user_id is null or reason_code is null
     or char_length(trim(reason_code)) not between 1 and 100 then
    raise exception 'link_initiation_invalid_request' using errcode = '22023';
  end if;
  update atum.app_link_initiations entry
  set state = 'cancelled', ticket_hash = null,
      cancelled_at = clock_timestamp(), cancel_reason = trim(reason_code)
  where entry.user_id = target_user_id
    and (target_app_id is null or entry.app_id = target_app_id)
    and entry.state in ('issued', 'bound');
  get diagnostics cancelled = row_count;
  return cancelled;
end;
$$;

create function atum_private.consume_app_link_initiation(
  target_initiation_id uuid,
  target_user_id uuid,
  target_app_id uuid,
  target_claim_id uuid
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare observed text;
begin
  if target_initiation_id is null or target_user_id is null
     or target_app_id is null or target_claim_id is null then
    raise exception 'link_initiation_invalid_request' using errcode = '22023';
  end if;
  observed := atum_private.observe_app_link_initiation_expiry(target_initiation_id);
  if observed is distinct from 'bound' then
    raise exception 'link_initiation_not_bound' using errcode = '42501';
  end if;
  update atum.app_link_initiations entry
  set state = 'consumed', consumed_at = clock_timestamp(), claim_id = target_claim_id
  where entry.id = target_initiation_id and entry.state = 'bound'
    and entry.user_id = target_user_id and entry.app_id = target_app_id;
  if not found then
    raise exception 'link_initiation_account_mismatch' using errcode = '42501';
  end if;
  return true;
end;
$$;

create function atum_private.expire_app_link_initiations(bounded_limit integer default 200)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare swept integer;
begin
  if bounded_limit is null or bounded_limit not between 1 and 1000 then
    raise exception 'link_initiation_invalid_request' using errcode = '22023';
  end if;
  with due as (
    select entry.id from atum.app_link_initiations entry
    where (entry.state = 'issued' and entry.ticket_expires_at <= clock_timestamp())
       or (entry.state = 'bound' and entry.binding_expires_at <= clock_timestamp())
    order by coalesce(entry.binding_expires_at, entry.ticket_expires_at), entry.id
    limit bounded_limit for update skip locked
  )
  update atum.app_link_initiations entry
  set state = 'expired', ticket_hash = null
  from due where entry.id = due.id;
  get diagnostics swept = row_count;
  return swept;
end;
$$;

create function atum_private.redeem_app_claim(
  target_claim_id uuid,
  target_user_id uuid,
  stable_idempotency_key text,
  canonical_request_digest text,
  target_initiation_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  claim atum.app_claims%rowtype;
  policy text;
  result jsonb;
begin
  -- Preserve the non-disclosure invariant of the original redemption
  -- authority: inactive accounts must not distinguish a live claim from an
  -- unknown one, including when initiation policy is required.
  perform atum_private.require_active_account_membership(target_user_id);
  select * into claim from atum.app_claims entry where entry.id = target_claim_id;
  if claim.id is null then
    return atum_private.redeem_app_claim(
      target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest
    );
  end if;
  -- A same-user replay is already settled authority and must not depend on a
  -- browser cookie that may have expired since the original redemption.
  if claim.status = 'redeemed' and claim.redeemed_user_id = target_user_id then
    return atum_private.redeem_app_claim(
      target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest
    );
  end if;
  select app.link_initiation_policy into policy from atum.apps app where app.id = claim.app_id;
  if policy = 'required' and target_initiation_id is null then
    raise exception 'link_initiation_required' using errcode = '42501';
  end if;
  result := atum_private.redeem_app_claim(
    target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest
  );
  if target_initiation_id is not null then
    perform atum_private.consume_app_link_initiation(
      target_initiation_id, target_user_id, claim.app_id, claim.id
    );
  end if;
  return result;
end;
$$;

create function atum.issue_app_link_initiation(
  target_user_id uuid, target_app_id uuid, candidate_origin text,
  candidate_ticket_hash text, ticket_ttl_seconds integer default 120,
  binding_ttl_seconds integer default 1800
)
returns jsonb language sql security invoker set search_path = ''
as $$ select atum_private.issue_app_link_initiation(
  target_user_id, target_app_id, candidate_origin, candidate_ticket_hash,
  ticket_ttl_seconds, binding_ttl_seconds
); $$;

create function atum.bind_app_link_initiation(candidate_ticket_hash text)
returns jsonb language sql security invoker set search_path = ''
as $$ select atum_private.bind_app_link_initiation(candidate_ticket_hash); $$;

create function atum.expire_app_link_initiations(bounded_limit integer default 200)
returns integer language sql security invoker set search_path = ''
as $$ select atum_private.expire_app_link_initiations(bounded_limit); $$;

create function atum.redeem_app_claim(
  target_claim_id uuid, target_user_id uuid, stable_idempotency_key text,
  canonical_request_digest text, target_initiation_id uuid
)
returns jsonb language sql security invoker set search_path = ''
as $$ select atum_private.redeem_app_claim(
  target_claim_id, target_user_id, stable_idempotency_key,
  canonical_request_digest, target_initiation_id
); $$;

create or replace function atum.redeem_app_claim(
  target_claim_id uuid, target_user_id uuid, stable_idempotency_key text,
  canonical_request_digest text
)
returns jsonb language sql security invoker set search_path = ''
as $$ select atum.redeem_app_claim(
  target_claim_id, target_user_id, stable_idempotency_key,
  canonical_request_digest, null::uuid
); $$;

create function atum.configure_app_link_initiation_policy(target_app_id uuid, target_policy text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  if target_app_id is null or target_policy not in ('optional', 'required') then
    raise exception 'link_initiation_invalid_policy' using errcode = '22023';
  end if;
  update atum.apps app set link_initiation_policy = target_policy where app.id = target_app_id;
  if not found then raise exception 'link_initiation_app_unavailable' using errcode = '55000'; end if;
  return true;
end;
$$;

create function atum_private.cancel_initiations_after_link_unlink()
returns trigger language plpgsql security definer set search_path = '' as $$
declare target_user_id uuid;
begin
  if old.authority_state in ('provisional', 'active') and new.authority_state = 'unlinked' then
    select installation.user_id into target_user_id
    from atum.app_installations installation where installation.id = new.installation_id;
    if target_user_id is not null then
      perform atum_private.cancel_app_link_initiations(target_user_id, new.app_id, 'link_unlinked');
    end if;
  end if;
  return new;
end;
$$;

create trigger app_account_links_cancel_initiations
  after update of authority_state on atum.app_account_links
  for each row execute function atum_private.cancel_initiations_after_link_unlink();

create function atum_private.cancel_initiations_after_membership_change()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if old.status = 'active' and new.status in ('suspended', 'deleted') and new.user_id is not null then
    perform atum_private.cancel_app_link_initiations(new.user_id, null, 'membership_' || new.status);
  end if;
  return new;
end;
$$;

create trigger account_memberships_cancel_initiations
  after update of status on atum.account_memberships
  for each row execute function atum_private.cancel_initiations_after_membership_change();

revoke all on function atum_private.observe_app_link_initiation_expiry(uuid) from public, anon, authenticated, service_role;
revoke all on function atum_private.issue_app_link_initiation(uuid,uuid,text,text,integer,integer) from public, anon, authenticated, service_role;
revoke all on function atum_private.bind_app_link_initiation(text) from public, anon, authenticated, service_role;
revoke all on function atum_private.cancel_app_link_initiations(uuid,uuid,text) from public, anon, authenticated, service_role;
revoke all on function atum_private.consume_app_link_initiation(uuid,uuid,uuid,uuid) from public, anon, authenticated, service_role;
revoke all on function atum_private.expire_app_link_initiations(integer) from public, anon, authenticated, service_role;
revoke all on function atum_private.redeem_app_claim(uuid,uuid,text,text,uuid) from public, anon, authenticated, service_role;
revoke all on function atum_private.cancel_initiations_after_link_unlink() from public, anon, authenticated, service_role;
revoke all on function atum_private.cancel_initiations_after_membership_change() from public, anon, authenticated, service_role;
revoke all on function atum.issue_app_link_initiation(uuid,uuid,text,text,integer,integer) from public, anon, authenticated, service_role;
revoke all on function atum.bind_app_link_initiation(text) from public, anon, authenticated, service_role;
revoke all on function atum.expire_app_link_initiations(integer) from public, anon, authenticated, service_role;
revoke all on function atum.redeem_app_claim(uuid,uuid,text,text,uuid) from public, anon, authenticated, service_role;
revoke all on function atum.configure_app_link_initiation_policy(uuid,text) from public, anon, authenticated, service_role;

grant execute on function atum_private.issue_app_link_initiation(uuid,uuid,text,text,integer,integer) to service_role;
grant execute on function atum_private.bind_app_link_initiation(text) to service_role;
grant execute on function atum_private.expire_app_link_initiations(integer) to service_role;
grant execute on function atum_private.redeem_app_claim(uuid,uuid,text,text,uuid) to service_role;
grant execute on function atum.issue_app_link_initiation(uuid,uuid,text,text,integer,integer) to service_role;
grant execute on function atum.bind_app_link_initiation(text) to service_role;
grant execute on function atum.expire_app_link_initiations(integer) to service_role;
grant execute on function atum.redeem_app_claim(uuid,uuid,text,text,uuid) to service_role;
grant execute on function atum.configure_app_link_initiation_policy(uuid,text) to service_role;

do $$
begin
  if exists (select 1 from atum.app_link_initiations) then
    raise exception 'app_link_initiations_must_start_empty';
  end if;
end;
$$;
