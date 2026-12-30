begin;
set local lock_timeout = '10s';

do $guard$
begin
  if exists(select 1 from atum_private.browser_import_admissions)
    or exists(select 1 from atum_private.browser_session_removals)
    or exists(select 1 from atum_private.browser_erase_tombstones)
    or exists(select 1 from atum_private.browser_import_commands) then
    raise exception '0283 rollback refused: browser import records exist';
  end if;
end $guard$;

drop function if exists atum.browser_import_command_complete(uuid,text,uuid,jsonb);
drop function if exists atum.browser_import_command_take(uuid,text,uuid,integer);
drop function if exists atum.browser_import_ack_commit(uuid,uuid,text,jsonb,boolean);
drop function if exists atum.browser_import_ack_context(uuid,uuid,text,uuid,uuid);
drop function if exists atum.browser_erase_request(uuid,uuid,jsonb,boolean);
drop function if exists atum.browser_session_removal_request(uuid,uuid,jsonb);
drop function if exists atum.browser_import_transfer_admit(uuid,uuid,jsonb,jsonb,boolean);
drop function if exists atum.browser_import_erase_context(uuid,uuid,uuid,text);
drop function if exists atum.browser_import_transfer_context(uuid,uuid,uuid,text,uuid);
drop function if exists atum.browser_import_recipient_read(uuid,uuid,jsonb,boolean);
drop function if exists atum.browser_import_recipient_read_context(uuid,uuid,jsonb);
drop function if exists atum.browser_import_recipient_publish(uuid,text,uuid,jsonb,boolean);
drop function if exists atum.browser_import_recipient_publish_context(uuid,text,uuid,text);
drop function if exists atum.browser_import_primary_computer(uuid,uuid);
drop function if exists atum_private.browser_import_binding(uuid,uuid);

drop trigger if exists browser_import_release_revoked_device on atum_private.device_services;
drop function if exists atum_private.browser_import_release_revoked_device();
drop function if exists atum_private.browser_import_sweep(timestamptz);
drop function if exists atum_private.browser_import_refresh_erase(uuid,timestamptz);
drop function if exists atum_private.browser_import_refresh_removal(uuid,timestamptz);
drop function if exists atum_private.browser_import_counts_valid(jsonb);

drop table atum_private.browser_import_ack_sequence_floors;
drop table atum_private.browser_import_owner_replays;
drop table atum_private.browser_import_pending_acks;
drop table atum_private.browser_import_commands;
drop table atum_private.browser_erase_tombstones;
drop table atum_private.browser_session_removals;
drop table atum_private.browser_import_admissions;
drop table atum_private.browser_import_recipient_keys;

commit;
