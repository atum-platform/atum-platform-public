begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(4);

-- 0195 retires callable one-project-one-room authority but deliberately keeps
-- immutable registries for historical encrypted rooms and identity collision
-- protection. This final-schema test asserts that supersession contract.
select ok(to_regclass('atum_private.company_room_services') is not null
  and to_regclass('atum_private.company_project_rooms') is not null,
  'historical encrypted project-room registries are retained');
select ok((select relrowsecurity from pg_class where oid='atum_private.company_room_services'::regclass)
  and (select relrowsecurity from pg_class where oid='atum_private.company_project_rooms'::regclass)
  and not has_table_privilege('service_role','atum_private.company_room_services','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role','atum_private.company_project_rooms','SELECT,INSERT,UPDATE,DELETE'),
  'historical room registries remain private under RLS');
select ok(to_regprocedure('atum.company_room_service_assign(uuid,text,text,text,text,uuid)') is null
  and to_regprocedure('atum.company_room_controller(uuid,text,uuid,uuid,jsonb)') is null
  and to_regprocedure('atum.company_project_room(uuid,uuid,uuid)') is null,
  'superseded project-room authority is no longer callable');
select ok(to_regprocedure('atum_private.company_room_context(uuid,text,uuid,uuid)') is null,
  'superseded private project-room context is removed');

select * from finish();
rollback;
