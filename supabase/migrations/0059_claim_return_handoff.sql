-- Browser return handoff after a public claim redemption. The claims/1 JSON
-- contract remains unchanged: this read-side projection is service-only and
-- yields the exact currently registered URI only for the user who redeemed
-- the claim. The browser never receives direct table access.

create function atum_private.redeemed_app_claim_return_uri(
  target_claim_id uuid,
  target_user_id uuid
)
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select claim.return_uri
  from atum.app_claims claim
  join atum.apps app
    on app.id = claim.app_id
   and app.status = 'active'
  join atum.app_claim_return_uris allowed
    on allowed.app_id = claim.app_id
   and allowed.app_version_id = claim.app_version_id
   and allowed.return_uri = claim.return_uri
  where claim.id = target_claim_id
    and claim.status = 'redeemed'
    and claim.redeemed_user_id = target_user_id
  limit 1
$$;

create function atum.redeemed_app_claim_return_uri(
  target_claim_id uuid,
  target_user_id uuid
)
returns text
language sql
stable
security invoker
set search_path = ''
as $$
  select atum_private.redeemed_app_claim_return_uri(target_claim_id, target_user_id)
$$;

revoke all on function atum_private.redeemed_app_claim_return_uri(uuid,uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum.redeemed_app_claim_return_uri(uuid,uuid)
  from public, anon, authenticated, service_role;

grant execute on function atum_private.redeemed_app_claim_return_uri(uuid,uuid)
  to service_role;
grant execute on function atum.redeemed_app_claim_return_uri(uuid,uuid)
  to service_role;
