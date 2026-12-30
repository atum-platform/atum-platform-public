-- 0202: retire the legacy desktop Store and monthly-hiring RPC surface.
--
-- 0191 closed the shared legacy wallet's checkout, spending and reward switches.
-- This migration completes Store retirement by removing every
-- API-role EXECUTE path to the remaining Store catalog, purchase, entitlement,
-- hiring and publication functions. It drops no table, row, function, sequence
-- or audit record: the immutable historic Store data stays available to a
-- privileged migration/operator path, but no API credential can reach it.
--
-- Deploy the Shell with /api/desktop/v1/store/** and
-- /api/desktop/v1/agents/hiring removed before applying this migration. The
-- matching down file restores only the exact pre-retirement service_role grants;
-- it does not reopen any 0191 commercial switch.
begin;

-- Preserve 0191's closed spending default. Do not constrain this shared switch:
-- it also serves managed inference and its historical recovery proofs. Store
-- retirement is enforced by the exact function privileges below, independently
-- of any later operator change to the shared switch.
update atum_private.proton_commercial_settings
   set spending_enabled = false
 where singleton and spending_enabled;

revoke execute on function
  atum.desktop_store_catalog(uuid),
  atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid,uuid),
  atum.desktop_catalog_entitlements(uuid),
  atum.desktop_hire_agent(uuid,uuid,uuid,integer,uuid,boolean),
  atum.publish_store_catalog(jsonb,text,uuid)
from public, anon, authenticated, service_role;

commit;
