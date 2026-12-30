-- Rollback of 0202_retire_legacy_store.sql. Run after restoring a Shell build
-- that still serves the retired desktop Store and hiring routes.
--
-- This restores only the direct service_role EXECUTE grants that existed before
-- 0202. It deliberately does not grant PUBLIC, anon or authenticated, and does
-- not reopen the legacy checkout/spending/reward switches sealed by 0191.
begin;

grant execute on function
  atum.desktop_store_catalog(uuid),
  atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid,uuid),
  atum.desktop_catalog_entitlements(uuid),
  atum.desktop_hire_agent(uuid,uuid,uuid,integer,uuid,boolean),
  atum.publish_store_catalog(jsonb,text,uuid)
to service_role;

commit;
