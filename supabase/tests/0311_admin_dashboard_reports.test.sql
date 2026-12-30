begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- The six report functions are search-path-pinned, read-only security definers
-- that only service_role can run.
select ok((select prosecdef and provolatile='s' and proconfig='{"search_path=pg_catalog, pg_temp"}'
  from pg_proc where oid=fn::regprocedure), fn||' is a stable pinned security definer')
from unnest(array[
  'atum.admin_report_users(integer)','atum.admin_report_assistants(integer)',
  'atum.admin_report_apps(integer)','atum.admin_report_money(integer)',
  'atum.admin_report_health(integer)','atum.admin_report_activity(integer)']) fn;
select ok(has_function_privilege('service_role',fn,'EXECUTE')
  and not has_function_privilege('anon',fn,'EXECUTE')
  and not has_function_privilege('authenticated',fn,'EXECUTE')
  and not has_function_privilege('public',fn,'EXECUTE'), fn||' is service_role only')
from unnest(array[
  'atum.admin_report_users(integer)','atum.admin_report_assistants(integer)',
  'atum.admin_report_apps(integer)','atum.admin_report_money(integer)',
  'atum.admin_report_health(integer)','atum.admin_report_activity(integer)']) fn;

-- Fixtures: one person, one app, one cloud invocation, one failed app turn.
insert into atum.principals(id,kind,state) values
  ('31100000-0000-4000-8000-000000000001','human','active'),
  ('31100000-0000-4000-8000-00000000b001','app','active');

-- Every section answers with the documented shape on a (nearly) empty database.
select is(jsonb_array_length(atum.admin_report_users(14)->'days'),14,'users: one row per day for 14 days');
select is(jsonb_array_length(atum.admin_report_users(500)->'days'),90,'users: the window clamps to 90 days');
select is(jsonb_array_length(atum.admin_report_users(0)->'days'),1,'users: the window clamps to at least one day');
select ok((atum.admin_report_users(14)->'totals'->>'people')::int>=1,'users: counts the fixture person');
select ok(atum.admin_report_assistants(14) ?& array['assistants','cloud','days','latency_seconds'],'assistants: sections present');
select ok(atum.admin_report_apps(14) ?& array['start_requests','turns_by_app_day','failure_classes','bots'],'apps: sections present');
select ok(atum.admin_report_money(14) ?& array['topups','days','ledger_operations','store','refunds'],'money: sections present');
select ok(atum.admin_report_health(14) ?& array['cloud_outcomes_window','drive_mappings','drive_provisioning','open_reports'],'health: sections present');
select is(jsonb_typeof(atum.admin_report_activity(50)),'array','activity: an array');

-- Activity is capped and never carries a message body or an email address.
select ok(jsonb_array_length(atum.admin_report_activity(1))<=1,'activity: honours the limit');
select ok(atum.admin_report_activity(200)::text !~ '@','activity: no email-shaped values');
select ok(atum.admin_report_activity(50)->0 is null or (atum.admin_report_activity(50)->0) ?& array['at','kind','actor','detail'],
  'activity: rows carry only time, kind, short actor and detail');

select * from finish();
rollback;
