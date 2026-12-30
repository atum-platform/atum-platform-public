-- Carry Moon's explicit provider consent through a fresh Atum-origin browser
-- initiation without asking the same user to approve the link twice. The
-- browser contributes no identity or consent authority: the database still
-- requires the authenticated Atum user, provider claim, sealed live initiation,
-- same app, same account, and bounded freshness.

alter table atum.app_link_initiations
  drop constraint app_link_initiations_consent_source_check;

alter table atum.app_link_initiations
  add constraint app_link_initiations_consent_source_check check (
    (state = 'consumed' and consent_source is not null
      and consent_source in (
        'user_confirmation', 'desktop_initiation', 'provider_authorization'
      ))
    or (state <> 'consumed' and consent_source is null)
  );

create or replace function atum_private.consume_app_link_initiation(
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
     or target_consent_source not in (
       'user_confirmation', 'desktop_initiation', 'provider_authorization'
     ) then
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
create or replace function atum_private.autocomplete_app_claim(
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
  consent_source text;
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
     or initiation.origin not in ('desktop', 'browser')
     or initiation.user_id <> target_user_id
     or initiation.app_id <> claim.app_id
     or initiation.bound_at < clock_timestamp() - make_interval(secs => silent_window_seconds) then
    raise exception 'link_initiation_not_eligible' using errcode = '42501';
  end if;

  consent_source := case initiation.origin
    when 'desktop' then 'desktop_initiation'
    else 'provider_authorization'
  end;
  result := atum_private.redeem_app_claim(
    target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest
  );
  perform atum_private.consume_app_link_initiation(
    initiation.id, target_user_id, claim.app_id, claim.id, consent_source
  );
  return result;
end;
$$;

comment on function atum.autocomplete_app_claim(uuid,uuid,text,text,uuid,integer)
  is 'Atomically redeems a provider claim for a fresh same-user Atum-origin desktop or browser initiation; browser payloads contribute no consent authority.';

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'atum.app_link_initiations'::regclass
      and conname = 'app_link_initiations_consent_source_check'
      and pg_get_constraintdef(oid) like '%provider_authorization%'
  ) then
    raise exception 'public_app_reconnect_consent_constraint_missing';
  end if;
end;
$$;
