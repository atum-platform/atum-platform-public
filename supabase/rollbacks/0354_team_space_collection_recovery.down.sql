begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regprocedure('atum.company_workspace_list_v18(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer)') is null
    or to_regprocedure('atum.company_channel_room_reset_unknown_create_v18(uuid,uuid,uuid,boolean)') is null
    or to_regprocedure('atum.company_channel_command_pre_0354(uuid,text,uuid,uuid,jsonb)') is null then
    raise exception '0354 rollback refused: migration is absent or partial';
  end if;
end $guard$;

drop function atum.company_workspace_list_v18(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer);
drop function atum.company_channel_room_reset_unknown_create_v18(uuid,uuid,uuid,boolean);

drop function atum.company_conversation_read_v15(uuid,text,uuid,uuid);
alter function atum.company_conversation_read_v15_pre_0354(uuid,text,uuid,uuid)
  rename to company_conversation_read_v15;
drop function atum.company_channel_read_v16(uuid,text,uuid,uuid);
alter function atum.company_channel_read_v16_pre_0354(uuid,text,uuid,uuid)
  rename to company_channel_read_v16;
drop function atum.company_channel_read_v14(uuid,text,uuid,uuid);
alter function atum.company_channel_read_v14_pre_0354(uuid,text,uuid,uuid)
  rename to company_channel_read_v14;
drop function atum.company_channel_command(uuid,text,uuid,uuid,jsonb);
alter function atum.company_channel_command_pre_0354(uuid,text,uuid,uuid,jsonb)
  rename to company_channel_command;
drop function atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text);
alter function atum.company_invite_link_command_pre_0354(uuid,text,uuid,uuid,uuid,jsonb,text)
  rename to company_invite_link_command;
drop function atum_private.company_admin_snapshot(uuid,uuid);
alter function atum_private.company_admin_snapshot_pre_0354(uuid,uuid)
  rename to company_admin_snapshot;
drop function atum_private.company_snapshot(uuid,uuid);
alter function atum_private.company_snapshot_pre_0354(uuid,uuid)
  rename to company_snapshot;

drop trigger company_conversation_capacity_guard on atum_private.company_conversations;
drop function atum_private.company_conversation_capacity_guard();
drop trigger company_channel_capacity_guard on atum_private.company_channels;
drop function atum_private.company_channel_capacity_guard();

alter table atum_private.company_channel_rooms
  drop constraint company_channel_room_reset_complete,
  drop column unknown_create_reset_attempt,
  drop column unknown_create_reset_at;

commit;
