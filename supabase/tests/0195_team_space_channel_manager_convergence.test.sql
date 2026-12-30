begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- 0173 may be present or absent before this migration.  The converged lineage
-- retains the historical evidence/room registries but provides no old runtime.
select ok(to_regclass('atum_private.team_space_legacy_service_records') is not null,
  'legacy service evidence has a durable private home');
select ok((select relrowsecurity from pg_class
  where oid='atum_private.team_space_legacy_service_records'::regclass)
  and not has_table_privilege('anon','atum_private.team_space_legacy_service_records','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated','atum_private.team_space_legacy_service_records','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role','atum_private.team_space_legacy_service_records','SELECT,INSERT,UPDATE,DELETE'),
  'legacy service evidence remains private under RLS');
select ok(to_regclass('atum_private.company_room_services') is not null
  and to_regclass('atum_private.company_project_rooms') is not null,
  'pre-existing room registries are retained for historical encrypted rooms');
select ok((select relrowsecurity from pg_class where oid='atum_private.company_room_services'::regclass)
  and (select relrowsecurity from pg_class where oid='atum_private.company_project_rooms'::regclass)
  and not has_table_privilege('service_role','atum_private.company_room_services','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role','atum_private.company_project_rooms','SELECT,INSERT,UPDATE,DELETE'),
  'retained room registries stay private and do not become a service API');

select ok(to_regclass('atum_private.company_service_hosting') is null
  and to_regclass('atum_private.company_service_devices') is null
  and to_regclass('atum_private.company_service_custody') is null,
  'converged lineage removes the stopped 0173 service state tables');
select ok(to_regprocedure('atum.company_service_hosting_set(uuid,boolean)') is null
  and to_regprocedure('atum.company_service_assignments(uuid,text)') is null
  and to_regprocedure('atum.company_service_projects(uuid,text)') is null
  and to_regprocedure('atum.company_service_controller(uuid,text,uuid,jsonb)') is null
  and to_regprocedure('atum.company_service_device_revoke(uuid,text,text,text,boolean)') is null
  and to_regprocedure('atum.company_service_device_replace(uuid,text,text,bigint)') is null
  and to_regprocedure('atum.company_service_device_reset_unpublished_create(uuid,text,text,bigint,uuid,boolean)') is null,
  'no callable 0173 manager or CoS authority remains');
select ok(to_regprocedure('atum.company_room_service_assign(uuid,text,text,text,text,uuid)') is null
  and to_regprocedure('atum.company_room_controller(uuid,text,uuid,uuid,jsonb)') is null
  and to_regprocedure('atum.company_project_room(uuid,uuid,uuid)') is null
  and to_regprocedure('atum_private.company_room_context(uuid,text,uuid,uuid)') is null,
  'no callable legacy room-manager authority is reopened during convergence');

-- 0196 keeps the prior body private as an implementation detail while the
-- forward wrapper owns the public service-role grant.  Rollback can restore it
-- without resurrecting an independent API in the forward lineage.
select ok(to_regprocedure('atum.company_workspace_command(uuid,text,uuid,jsonb)') is not null
  and to_regprocedure('atum.company_workspace_command_v1(uuid,text,uuid,jsonb)') is not null
  and not has_function_privilege('service_role','atum.company_workspace_command_v1(uuid,text,uuid,jsonb)','EXECUTE'),
  'forward lineage keeps the prior workspace body private behind the current command');
select * from finish();
rollback;
