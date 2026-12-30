begin;

drop function if exists atum.drive_share_open_for_subject(text, text, uuid, text, text, jsonb);
drop function if exists atum.drive_share_revoke_for_subject(text, text, uuid, uuid);
drop function if exists atum.drive_share_confirm_for_subject(text, text, uuid, jsonb, jsonb);
drop function if exists atum.drive_share_prepare_for_subject(text, text, jsonb, jsonb);
drop function if exists atum.drive_share_read_for_subject(text, text, uuid);
drop function if exists atum.drive_share_list_for_subject(text, text, text, integer, uuid);
drop function if exists atum.work_mobile_sync_mint_admitted(text, text, text, integer, integer);
drop function if exists atum.work_mobile_sync_hosts_admitted(text, text, text, integer, integer, boolean);
drop function if exists atum.owner_location_report_status(uuid, text, text, text, text, text);
drop function if exists atum.matrix_me_read(text, text);

notify pgrst, 'reload schema';
commit;
