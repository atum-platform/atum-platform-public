-- Rollback 0415 discards registered panel declarations (presentation data only).
-- App/version registrations survive. Reapply restores an empty declaration table;
-- staged versions may be registered again, activated versions need a new version.
begin;
set local lock_timeout='10s';
lock table atum.app_panels in access exclusive mode;
drop function atum.app_panel_declaration(uuid);
drop function atum.register_app_panel(uuid,uuid,jsonb);
drop table atum.app_panels;
notify pgrst, 'reload schema';
commit;
