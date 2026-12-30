-- Team Space T1: retire the stopped per-company manager/CoS runtime before the
-- single shared channel-room manager is introduced. 0173 may be present in a
-- fresh reset and absent in a production-shaped history; both paths converge.
-- Existing Matrix rooms and their immutable service bindings are retained.
begin;

create table if not exists atum_private.team_space_legacy_service_records (
  source text not null,
  record jsonb not null,
  archived_at timestamptz not null default clock_timestamp(),
  primary key (source,record)
);
alter table atum_private.team_space_legacy_service_records enable row level security;
revoke all on atum_private.team_space_legacy_service_records
  from public,anon,authenticated,service_role,ledger_service;

do $$
begin
  if to_regclass('atum_private.company_service_hosting') is not null then
    execute 'insert into atum_private.team_space_legacy_service_records(source,record)
      select ''0173:hosting'',to_jsonb(t) from atum_private.company_service_hosting t on conflict do nothing';
  end if;
  if to_regclass('atum_private.company_service_devices') is not null then
    execute 'insert into atum_private.team_space_legacy_service_records(source,record)
      select ''0173:device'',to_jsonb(t) from atum_private.company_service_devices t on conflict do nothing';
  end if;
  if to_regclass('atum_private.company_service_custody') is not null then
    execute 'insert into atum_private.team_space_legacy_service_records(source,record)
      select ''0173:custody'',to_jsonb(t) from atum_private.company_service_custody t on conflict do nothing';
  end if;
  if to_regclass('atum_private.company_room_services') is not null then
    execute 'insert into atum_private.team_space_legacy_service_records(source,record)
      select ''0170:room-service'',to_jsonb(t) from atum_private.company_room_services t on conflict do nothing';
  end if;
end $$;

-- Remove every callable route into the superseded dual-service runtime. The
-- guarded dynamic statements make the migration valid on either lineage.
do $$
begin
  if to_regclass('atum_private.company_service_devices') is not null then
    execute 'drop function if exists atum_private.company_service_projection(atum_private.company_service_devices)';
  end if;
  execute 'drop function if exists atum.company_service_hosting_set(uuid,boolean)';
  execute 'drop function if exists atum.company_service_assignments(uuid,text)';
  execute 'drop function if exists atum.company_service_projects(uuid,text)';
  execute 'drop function if exists atum.company_service_controller(uuid,text,uuid,jsonb)';
  execute 'drop function if exists atum.company_service_device_revoke(uuid,text,text,text,boolean)';
  execute 'drop function if exists atum.company_service_device_replace(uuid,text,text,bigint)';
  execute 'drop function if exists atum.company_service_device_reset_unpublished_create(uuid,text,text,bigint,uuid,boolean)';
  execute 'drop function if exists atum.company_room_service_assign(uuid,text,text,text,text,uuid)';
  execute 'drop function if exists atum.company_room_controller(uuid,text,uuid,uuid,jsonb)';
  execute 'drop function if exists atum.company_project_room(uuid,uuid,uuid)';
  execute 'drop function if exists atum_private.company_room_context(uuid,text,uuid,uuid)';
end $$;

drop table if exists atum_private.company_service_custody;
drop table if exists atum_private.company_service_devices;
drop table if exists atum_private.company_service_hosting;

-- Retain company_room_services and company_project_rooms as historical evidence
-- for existing encrypted project rooms. They grant no callable authority after
-- the drops above, and 0177 still uses the service registry to prevent a human
-- from claiming one of those Matrix identities.
commit;
