-- 0413: silent claim completion is bound to the member's own initiation.
--
-- Security-audit lead claims/autocomplete_app_claim/silent-redeem-not-bound-to-provider-attempt
-- (2026-11-06). atum_private.autocomplete_app_claim (0136) treated "the member has a fresh,
-- same-app bound initiation" as consent for ANY pending same-app claim, so an attacker's
-- stockpiled, unredeemed claim token presented in a victim's browser inside the 600 s window
-- linked the victim's Atum identity to the attacker's app account without any confirmation.
--
-- A claim the provider minted before this initiation was bound cannot have been produced by
-- this initiation's authorize redirect, so it is refused for silent completion. The refusal is
-- the existing link_initiation_not_eligible: the page keeps the claim pending and falls back to
-- the explicit Connect confirmation (redeem_app_claim), which is unchanged. A claim that carries
-- a provider attempt (claims/2) is also never silent here: it belongs to the principal path and
-- must pass matrix_confirm_app_link, not the user-initiation shortcut.
--
-- Residual (owner decision recorded in docs/session-logs/2026-11-06-audit-leads-platform.md):
-- a claim minted AFTER the bind is still accepted, because user-origin starts do not yet carry a
-- provider-echoed attempt. Closing that fully needs the provider to echo `attempt` (claims/2)
-- for user starts, which is a provider change and is not made here.
--
-- Same signature, grants and comments as 0136 (create or replace keeps them).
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

  -- Identity precedes initiation row locks, matching Disconnect and the
  -- ordinary claim redemption path. No row/identity deadlock on browser return.
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.identity:' || claim.app_id::text || ':' || target_user_id::text, 0
  ));
  observed := atum_private.observe_app_link_initiation_expiry(target_initiation_id);
  select * into initiation from atum.app_link_initiations entry
  where entry.id = target_initiation_id;
  if initiation.id is null or observed is distinct from 'bound'
     or initiation.origin not in ('desktop', 'browser')
     or initiation.user_id is distinct from target_user_id
     or initiation.app_id <> claim.app_id
     or initiation.bound_at < clock_timestamp() - make_interval(secs => silent_window_seconds)
     -- 0413: the claim must have been minted by the provider after this initiation was bound,
     -- and must not be a provider-attempt (principal path) claim.
     or claim.created_at < initiation.bound_at
     or claim.link_attempt_hash is not null then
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
