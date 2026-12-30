-- Roll back only before any file intent or OpenCloud Space effect exists.
begin;

do $$
begin
  if exists(select 1 from atum_private.company_drive_files)
    or exists(select 1 from atum_private.company_drive_spaces where space_id is not null) then
    raise exception 'unsafe_0225_rollback';
  end if;
end $$;

drop trigger if exists company_drive_mapping_changed on atum_private.drive_mappings;
drop trigger if exists company_drive_membership_changed on atum_private.company_memberships;

drop function if exists atum.company_drive_file_ingress_settle(text,uuid,text,jsonb,text,integer,text,text);
drop function if exists atum.company_drive_file_ingress_check(text,uuid,text);
drop function if exists atum.company_drive_file_download_grant(uuid,uuid,uuid,uuid,integer,text);
drop function if exists atum.company_drive_file_publish(uuid,uuid,uuid,uuid,jsonb);
drop function if exists atum.company_drive_file_status(uuid,uuid,uuid,uuid);
drop function if exists atum.company_drive_file_reserve(uuid,uuid,uuid,jsonb,text);
drop function if exists atum.company_drive_space_settle(uuid,uuid,text,text,text,jsonb,bigint,uuid[]);
drop function if exists atum.company_drive_space_guard(uuid,uuid);
drop function if exists atum.company_drive_space_claim();
drop function if exists atum_private.company_drive_issue_file_grant(uuid,uuid,text,text);
drop function if exists atum_private.company_drive_file_ref(atum_private.company_drive_files);
drop function if exists atum_private.company_drive_member_projection(uuid);
drop function if exists atum_private.company_drive_mapping_changed();
drop function if exists atum_private.company_drive_membership_changed();
drop function if exists atum_private.company_drive_space_enqueue(uuid);
drop function if exists atum_private.company_drive_authority(uuid,uuid,uuid,boolean);

drop table if exists atum_private.company_drive_file_grants;
drop table if exists atum_private.company_drive_files;
drop table if exists atum_private.company_drive_space_outbox;
drop table if exists atum_private.company_drive_spaces;
drop function if exists atum_private.company_drive_resource_valid(jsonb);

commit;
