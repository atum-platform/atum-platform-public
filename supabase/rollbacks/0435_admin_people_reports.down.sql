-- Rollback for 0435_admin_people_reports.sql: drops the owner console's people reports.
-- Read-only functions only; no data, table or grant outside them is touched.
begin;
drop function if exists atum.admin_user_detail(uuid, integer, timestamptz, text);
drop function if exists atum.admin_report_people(integer);
drop function if exists atum_private.admin_people_facts(uuid[]);
commit;
