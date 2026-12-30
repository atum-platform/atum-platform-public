-- Let a fresh desktop-origin app-link initiation carry the user's provider-side
-- consent through claim redemption. The browser cannot assert this authority:
-- the database verifies the bound initiation, Atum user, app, and freshness,
-- then redeems the provider claim and consumes the initiation atomically.

alter table atum.app_link_initiations
  add column consent_source text;

-- Existing consumed initiations were completed through the explicit Atum
-- confirmation control, so their provenance is known and can be backfilled.
update atum.app_link_initiations
set consent_source = 'user_confirmation'
where state = 'consumed';

alter table atum.app_link_initiations
  add constraint app_link_initiations_consent_source_check check (
    (state = 'consumed' and consent_source is not null
      and consent_source in ('user_confirmation', 'desktop_initiation'))
    or (state <> 'consumed' and consent_source is null)
  );

create function atum_private.consume_app_link_initiation(
  target_initiation_id uuid,
  target_user_id uuid,
  target_app_id uuid,
  target_claim_id uuid,
  target_consent_source text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare observed text;
begin
  if target_initiation_id is null or target_user_id is null
     or target_app_id is null or target_claim_id is null
     or target_consent_source is null
     or target_consent_source not in ('user_confirmation', 'desktop_initiation') then
    raise exception 'link_initiation_invalid_request' using errcode = '22023';
  end if;
  observed := atum_private.observe_app_link_initiation_expiry(target_initiation_id);
  if observed is distinct from 'bound' then
    raise exception 'link_initiation_not_bound' using errcode = '42501';
  end if;
  update atum.app_link_initiations entry
  set state = 'consumed', consumed_at = clock_timestamp(), claim_id = target_claim_id,
      consent_source = target_consent_source
  where entry.id = target_initiation_id and entry.state = 'bound'
    and entry.user_id = target_user_id and entry.app_id = target_app_id;
  if not found then
    raise exception 'link_initiation_account_mismatch' using errcode = '42501';
  end if;
  return true;
end;
$$;

create or replace function atum_private.consume_app_link_initiation(
  target_initiation_id uuid,
  target_user_id uuid,
  target_app_id uuid,
  target_claim_id uuid
)
returns boolean
language sql
security definer
set search_path = ''
as $$ select atum_private.consume_app_link_initiation(
  target_initiation_id, target_user_id, target_app_id, target_claim_id,
  'user_confirmation'
); $$;

-- Explicit confirmation stays available as a recovery path. Optional-policy
-- apps may fall back when a stale/superseded initiation is present; a sealed
-- initiation for another Atum user remains a hard failure.
create or replace function atum_private.redeem_app_claim(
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
  initiation atum.app_link_initiations%rowtype;
  policy text;
  observed text;
  result jsonb;
begin
  perform atum_private.require_active_account_membership(target_user_id);
  select * into claim from atum.app_claims entry where entry.id = target_claim_id;
  if claim.id is null then
    return atum_private.redeem_app_claim(
      target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest
    );
  end if;
  if claim.status = 'redeemed' and claim.redeemed_user_id = target_user_id then
    return atum_private.redeem_app_claim(
      target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest
    );
  end if;
  select app.link_initiation_policy into policy from atum.apps app where app.id = claim.app_id;
  if policy = 'required' and target_initiation_id is null then
    raise exception 'link_initiation_required' using errcode = '42501';
  end if;

  if target_initiation_id is not null then
    select * into initiation from atum.app_link_initiations entry
    where entry.id = target_initiation_id;
    if initiation.id is not null and initiation.user_id <> target_user_id then
      raise exception 'link_initiation_account_mismatch' using errcode = '42501';
    end if;
    observed := atum_private.observe_app_link_initiation_expiry(target_initiation_id);
    select * into initiation from atum.app_link_initiations entry
    where entry.id = target_initiation_id;
  end if;

  if policy = 'required' and (
    initiation.id is null or observed is distinct from 'bound'
    or initiation.app_id <> claim.app_id
  ) then
    raise exception 'link_initiation_not_bound' using errcode = '42501';
  end if;

  result := atum_private.redeem_app_claim(
    target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest
  );
  if initiation.id is not null and observed = 'bound'
     and initiation.user_id = target_user_id and initiation.app_id = claim.app_id then
    perform atum_private.consume_app_link_initiation(
      initiation.id, target_user_id, claim.app_id, claim.id, 'user_confirmation'
    );
  end if;
  return result;
end;
$$;

create function atum_private.autocomplete_app_claim(
  target_claim_id uuid,
  target_user_id uuid,
  stable_idempotency_key text,
  canonical_request_digest text,
  target_initiation_id uuid,
  silent_window_seconds integer default 600
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  claim atum.app_claims%rowtype;
  initiation atum.app_link_initiations%rowtype;
  observed text;
  result jsonb;
begin
  if target_initiation_id is null or silent_window_seconds is null
     or silent_window_seconds not between 60 and 600 then
    raise exception 'link_initiation_invalid_request' using errcode = '22023';
  end if;
  perform atum_private.require_active_account_membership(target_user_id);
  select * into claim from atum.app_claims entry where entry.id = target_claim_id;
  if claim.id is null then
    return atum_private.redeem_app_claim(
      target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest
    );
  end if;
  if claim.status = 'redeemed' and claim.redeemed_user_id = target_user_id then
    return atum_private.redeem_app_claim(
      target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest
    );
  end if;

  observed := atum_private.observe_app_link_initiation_expiry(target_initiation_id);
  select * into initiation from atum.app_link_initiations entry
  where entry.id = target_initiation_id;
  if initiation.id is null or observed is distinct from 'bound'
     or initiation.origin <> 'desktop'
     or initiation.user_id <> target_user_id
     or initiation.app_id <> claim.app_id
     or initiation.bound_at < clock_timestamp() - make_interval(secs => silent_window_seconds) then
    raise exception 'link_initiation_not_eligible' using errcode = '42501';
  end if;

  result := atum_private.redeem_app_claim(
    target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest
  );
  perform atum_private.consume_app_link_initiation(
    initiation.id, target_user_id, claim.app_id, claim.id, 'desktop_initiation'
  );
  return result;
end;
$$;

create function atum.autocomplete_app_claim(
  target_claim_id uuid,
  target_user_id uuid,
  stable_idempotency_key text,
  canonical_request_digest text,
  target_initiation_id uuid,
  silent_window_seconds integer default 600
)
returns jsonb
language sql
security invoker
set search_path = ''
as $$ select atum_private.autocomplete_app_claim(
  target_claim_id, target_user_id, stable_idempotency_key,
  canonical_request_digest, target_initiation_id, silent_window_seconds
); $$;

revoke all on function atum_private.consume_app_link_initiation(uuid,uuid,uuid,uuid,text)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.autocomplete_app_claim(uuid,uuid,text,text,uuid,integer)
  from public, anon, authenticated, service_role;
revoke all on function atum.autocomplete_app_claim(uuid,uuid,text,text,uuid,integer)
  from public, anon, authenticated, service_role;

grant execute on function atum_private.autocomplete_app_claim(uuid,uuid,text,text,uuid,integer)
  to service_role;
grant execute on function atum.autocomplete_app_claim(uuid,uuid,text,text,uuid,integer)
  to service_role;

do $$
begin
  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'atum' and table_name = 'app_link_initiations'
      and column_name = 'consent_source'
  ) then
    raise exception 'app_link_consent_source_missing';
  end if;
end;
$$;
