begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- 0173 is historical after 0195. Keep this filename so the full replay proves
-- that both a once-applied 0173 lineage and a fresh reset converge on the same
-- narrow T1 authority instead of accidentally reopening the manager/CoS pair.
select ok(to_regclass('atum_private.team_space_legacy_service_records') is not null,
  'legacy company-service evidence is retained');
select ok((select relrowsecurity from pg_class
  where oid='atum_private.team_space_legacy_service_records'::regclass)
  and not has_table_privilege('anon','atum_private.team_space_legacy_service_records','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated','atum_private.team_space_legacy_service_records','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role','atum_private.team_space_legacy_service_records','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('ledger_service','atum_private.team_space_legacy_service_records','SELECT,INSERT,UPDATE,DELETE'),
  'legacy evidence remains private under RLS');

select ok(to_regclass('atum_private.company_service_hosting') is null
  and to_regclass('atum_private.company_service_devices') is null
  and to_regclass('atum_private.company_service_custody') is null,
  'superseded per-company runtime and custody tables stay removed');
select ok(to_regprocedure('atum.company_service_hosting_set(uuid,boolean)') is null
  and to_regprocedure('atum.company_service_assignments(uuid,text)') is null
  and to_regprocedure('atum.company_service_projects(uuid,text)') is null
  and to_regprocedure('atum.company_service_controller(uuid,text,uuid,jsonb)') is null
  and to_regprocedure('atum.company_service_device_revoke(uuid,text,text,text,boolean)') is null
  and to_regprocedure('atum.company_service_device_replace(uuid,text,text,bigint)') is null
  and to_regprocedure('atum.company_service_device_reset_unpublished_create(uuid,text,text,bigint,uuid,boolean)') is null,
  'no public per-company service runtime authority survives');
select ok(to_regprocedure('atum.company_room_service_assign(uuid,text,text,text,text,uuid)') is null
  and to_regprocedure('atum.company_room_controller(uuid,text,uuid,uuid,jsonb)') is null
  and to_regprocedure('atum.company_project_room(uuid,uuid,uuid)') is null
  and to_regprocedure('atum_private.company_room_context(uuid,text,uuid,uuid)') is null,
  'no legacy room-manager callable survives');

select ok(to_regclass('atum_private.company_channel_manager') is not null
  and to_regclass('atum_private.company_channel_manager_custody') is not null,
  'the singleton channel manager owns the forward runtime and custody state');
select ok(has_function_privilege('service_role','atum.company_channel_manager_assignment(uuid,text)','EXECUTE')
  and has_function_privilege('service_role','atum.company_channel_manager_controller(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.company_channel_manager_assignment(uuid,text)','EXECUTE')
  and not has_function_privilege('anon','atum.company_channel_manager_controller(uuid,text,uuid,jsonb)','EXECUTE'),
  'only the controller service role can use the replacement manager');

select * from finish();
rollback;
