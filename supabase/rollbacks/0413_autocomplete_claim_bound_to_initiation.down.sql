-- Rollback of 0413: restores the 0136 body (silent completion without the claim/initiation
-- ordering check). Data is untouched; only the function body changes back.
begin;
set local lock_timeout='10s';
create or replace function atum_private.autocomplete_app_claim(
  target_claim_id uuid, target_user_id uuid, stable_idempotency_key text,
  canonical_request_digest text, target_initiation_id uuid, silent_window_seconds integer default 600)
returns jsonb language plpgsql security definer set search_path = '' as $$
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
    return atum_private.redeem_app_claim(target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest);
  end if;
  if claim.status = 'redeemed' and claim.redeemed_user_id = target_user_id then
    return atum_private.redeem_app_claim(target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest);
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.identity:' || claim.app_id::text || ':' || target_user_id::text, 0));
  observed := atum_private.observe_app_link_initiation_expiry(target_initiation_id);
  select * into initiation from atum.app_link_initiations entry where entry.id = target_initiation_id;
  if initiation.id is null or observed is distinct from 'bound'
     or initiation.origin not in ('desktop', 'browser')
     or initiation.user_id is distinct from target_user_id
     or initiation.app_id <> claim.app_id
     or initiation.bound_at < clock_timestamp() - make_interval(secs => silent_window_seconds) then
    raise exception 'link_initiation_not_eligible' using errcode = '42501';
  end if;
  consent_source := case initiation.origin when 'desktop' then 'desktop_initiation' else 'provider_authorization' end;
  result := atum_private.redeem_app_claim(target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest);
  perform atum_private.consume_app_link_initiation(initiation.id, target_user_id, claim.app_id, claim.id, consent_source);
  return result;
end;
$$;
commit;
