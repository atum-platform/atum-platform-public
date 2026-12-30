-- Keep the cross-origin portion of an app-link attempt non-identifying while
-- making abandoned browser work observable. The provider-facing attempt token
-- is random, short lived, and stored by Atum only as a SHA-256 digest. It is
-- context, never link or claim authority.

alter table atum.app_link_initiations
  add column provider_attempt_hash text,
  add column expired_at timestamptz,
  add column expiry_reason text;

-- Production may already contain terminal expired rows from lazy observation.
-- Backfill only typed, non-identifying expiry metadata; no identity or link
-- authority changes.
update atum.app_link_initiations entry
set expired_at = coalesce(entry.binding_expires_at, entry.ticket_expires_at),
    expiry_reason = case when entry.bound_at is null
      then 'ticket_unopened' else 'browser_incomplete' end
where entry.state = 'expired';

alter table atum.app_link_initiations
  add constraint app_link_initiations_provider_attempt_hash_check check (
    provider_attempt_hash is null or provider_attempt_hash ~ '^[0-9a-f]{64}$'
  ),
  add constraint app_link_initiations_expiry_observation_check check (
    (state = 'expired' and expired_at is not null
      and expiry_reason in ('ticket_unopened', 'browser_incomplete'))
    or (state <> 'expired' and expired_at is null and expiry_reason is null)
  );

create unique index app_link_initiations_provider_attempt_hash_key
  on atum.app_link_initiations (provider_attempt_hash)
  where provider_attempt_hash is not null;

create or replace function atum_private.observe_app_link_initiation_expiry(target_initiation_id uuid)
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
    set state = 'expired', ticket_hash = null, expired_at = clock_timestamp(),
        expiry_reason = case when initiation.state = 'issued'
          then 'ticket_unopened' else 'browser_incomplete' end
    where entry.id = initiation.id;
    return 'expired';
  end if;
  return initiation.state;
end;
$$;

create function atum_private.issue_app_link_initiation_v2(
  target_user_id uuid,
  target_app_id uuid,
  candidate_origin text,
  candidate_ticket_hash text,
  candidate_provider_attempt_hash text,
  ticket_ttl_seconds integer default 120,
  binding_ttl_seconds integer default 1800
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  issued jsonb;
  target_initiation_id uuid;
begin
  if candidate_provider_attempt_hash is null
     or candidate_provider_attempt_hash !~ '^[0-9a-f]{64}$'
     or candidate_provider_attempt_hash = candidate_ticket_hash then
    raise exception 'link_initiation_invalid_request' using errcode = '22023';
  end if;
  issued := atum_private.issue_app_link_initiation(
    target_user_id, target_app_id, candidate_origin, candidate_ticket_hash,
    ticket_ttl_seconds, binding_ttl_seconds
  );
  target_initiation_id := (issued ->> 'initiation_id')::uuid;
  update atum.app_link_initiations entry
  set provider_attempt_hash = candidate_provider_attempt_hash
  where entry.id = target_initiation_id and entry.state = 'issued';
  if not found then
    raise exception 'link_initiation_issue_failed' using errcode = '55000';
  end if;
  return issued;
end;
$$;

create function atum_private.bind_app_link_initiation_v2(
  candidate_ticket_hash text,
  candidate_provider_attempt_hash text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_initiation_id uuid;
begin
  if candidate_ticket_hash is null or candidate_ticket_hash !~ '^[0-9a-f]{64}$'
     or candidate_provider_attempt_hash is null
     or candidate_provider_attempt_hash !~ '^[0-9a-f]{64}$' then
    return null;
  end if;
  select entry.id into target_initiation_id
  from atum.app_link_initiations entry
  where entry.ticket_hash = candidate_ticket_hash
    and entry.provider_attempt_hash = candidate_provider_attempt_hash
  for update;
  if target_initiation_id is null then return null; end if;
  return atum_private.bind_app_link_initiation(candidate_ticket_hash);
end;
$$;

create function atum_private.expire_app_link_initiations_v2(bounded_limit integer default 200)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  result jsonb;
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
  ), updated as (
    update atum.app_link_initiations entry
    set state = 'expired', ticket_hash = null, expired_at = clock_timestamp(),
        expiry_reason = case when entry.state = 'issued'
          then 'ticket_unopened' else 'browser_incomplete' end
    from due where entry.id = due.id
    returning entry.origin, entry.expiry_reason,
      greatest(0, floor(extract(epoch from clock_timestamp() - entry.issued_at)))::integer as age_seconds
  )
  select pg_catalog.jsonb_build_object(
    'expired_total', count(*)::integer,
    'ticket_unopened_desktop', count(*) filter (
      where origin = 'desktop' and expiry_reason = 'ticket_unopened')::integer,
    'ticket_unopened_browser', count(*) filter (
      where origin = 'browser' and expiry_reason = 'ticket_unopened')::integer,
    'browser_incomplete_desktop', count(*) filter (
      where origin = 'desktop' and expiry_reason = 'browser_incomplete')::integer,
    'browser_incomplete_browser', count(*) filter (
      where origin = 'browser' and expiry_reason = 'browser_incomplete')::integer,
    'oldest_age_seconds', coalesce(max(age_seconds), 0)::integer
  ) into result from updated;
  return result;
end;
$$;

create or replace function atum_private.expire_app_link_initiations(bounded_limit integer default 200)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare result jsonb;
begin
  result := atum_private.expire_app_link_initiations_v2(bounded_limit);
  return (result ->> 'expired_total')::integer;
end;
$$;

create function atum_private.app_link_initiation_status(
  target_user_id uuid,
  target_app_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  initiation atum.app_link_initiations%rowtype;
begin
  if target_user_id is null or target_app_id is null then
    raise exception 'link_initiation_invalid_request' using errcode = '22023';
  end if;
  perform atum_private.require_active_account_membership(target_user_id);
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.link-initiation:' || target_user_id::text || ':' || target_app_id::text, 0
  ));
  select * into initiation from atum.app_link_initiations entry
  where entry.user_id = target_user_id and entry.app_id = target_app_id
  order by entry.issued_at desc, entry.id desc limit 1;
  if initiation.id is null then
    return pg_catalog.jsonb_build_object('browser_step', 'idle');
  end if;
  if initiation.state in ('issued', 'bound') then
    if (initiation.state = 'issued' and initiation.ticket_expires_at > clock_timestamp())
       or (initiation.state = 'bound' and initiation.binding_expires_at > clock_timestamp()) then
      return pg_catalog.jsonb_build_object('browser_step', 'in_progress');
    end if;
    perform atum_private.observe_app_link_initiation_expiry(initiation.id);
    select * into initiation from atum.app_link_initiations entry where entry.id = initiation.id;
    if initiation.state in ('issued', 'bound') then
      return pg_catalog.jsonb_build_object('browser_step', 'in_progress');
    end if;
  end if;
  if initiation.state = 'expired' then
    return pg_catalog.jsonb_build_object('browser_step', 'incomplete');
  end if;
  return pg_catalog.jsonb_build_object('browser_step', 'idle');
end;
$$;

create function atum.issue_app_link_initiation_v2(
  target_user_id uuid, target_app_id uuid, candidate_origin text,
  candidate_ticket_hash text, candidate_provider_attempt_hash text,
  ticket_ttl_seconds integer default 120,
  binding_ttl_seconds integer default 1800
)
returns jsonb language sql security invoker set search_path = ''
as $$ select atum_private.issue_app_link_initiation_v2(
  target_user_id, target_app_id, candidate_origin, candidate_ticket_hash,
  candidate_provider_attempt_hash, ticket_ttl_seconds, binding_ttl_seconds
); $$;

create function atum.bind_app_link_initiation_v2(
  candidate_ticket_hash text, candidate_provider_attempt_hash text
)
returns jsonb language sql security invoker set search_path = ''
as $$ select atum_private.bind_app_link_initiation_v2(
  candidate_ticket_hash, candidate_provider_attempt_hash
); $$;

create function atum.expire_app_link_initiations_v2(bounded_limit integer default 200)
returns jsonb language sql security invoker set search_path = ''
as $$ select atum_private.expire_app_link_initiations_v2(bounded_limit); $$;

create function atum.app_link_initiation_status(target_user_id uuid, target_app_id uuid)
returns jsonb language sql security invoker set search_path = ''
as $$ select atum_private.app_link_initiation_status(target_user_id, target_app_id); $$;

revoke all on function atum_private.issue_app_link_initiation_v2(uuid,uuid,text,text,text,integer,integer)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.bind_app_link_initiation_v2(text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.expire_app_link_initiations_v2(integer)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.app_link_initiation_status(uuid,uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum.issue_app_link_initiation_v2(uuid,uuid,text,text,text,integer,integer)
  from public, anon, authenticated, service_role;
revoke all on function atum.bind_app_link_initiation_v2(text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.expire_app_link_initiations_v2(integer)
  from public, anon, authenticated, service_role;
revoke all on function atum.app_link_initiation_status(uuid,uuid)
  from public, anon, authenticated, service_role;

grant execute on function atum_private.issue_app_link_initiation_v2(uuid,uuid,text,text,text,integer,integer)
  to service_role;
grant execute on function atum_private.bind_app_link_initiation_v2(text,text) to service_role;
grant execute on function atum_private.expire_app_link_initiations_v2(integer) to service_role;
grant execute on function atum_private.app_link_initiation_status(uuid,uuid) to service_role;
grant execute on function atum.issue_app_link_initiation_v2(uuid,uuid,text,text,text,integer,integer)
  to service_role;
grant execute on function atum.bind_app_link_initiation_v2(text,text) to service_role;
grant execute on function atum.expire_app_link_initiations_v2(integer) to service_role;
grant execute on function atum.app_link_initiation_status(uuid,uuid) to service_role;
