-- 0286 rollback: remove conversation work discovery and crash-safe create/bind
-- state. Refuse once any create was attempted or exact room binding was stored;
-- 0279 cannot represent that recovery evidence without these columns.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regprocedure('atum.company_conversation_room_work_v12(uuid,text,uuid,uuid)') is null
    or to_regprocedure('atum.company_conversation_room_lifecycle_v12(uuid,text,uuid,jsonb,jsonb)') is null
    or to_regprocedure('atum.company_conversation_room_reset_unknown_create_v12(uuid,uuid,uuid,boolean)') is null
    or to_regprocedure('atum_private.company_conversation_room_lifecycle_projection_v12(atum_private.company_channel_manager,uuid,jsonb,jsonb,atum_private.company_conversation_rooms)') is null
    or to_regprocedure('atum.company_member_revoke_pre_0286(text,uuid,uuid,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_member_removal_complete_pre_0286(uuid,text,uuid,uuid)') is null
    or to_regprocedure('atum.company_room_target_reconciled_v12_pre_0286(uuid,text,uuid,jsonb,jsonb)') is null
    or to_regprocedure('atum_private.company_conversation_projection_pre_0286(uuid,uuid,uuid)') is null
    or to_regclass('atum_private.company_member_removal_conversations') is null
    or not exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='company_conversation_rooms' and column_name='attempt') then
    raise exception '0286 rollback refused: forward state missing or partial';
  end if;
  if exists(select 1 from atum_private.company_conversation_rooms
      where create_state<>'new' or room_digest is not null or room is not null
        or unknown_create_reset_at is not null or unknown_create_reset_attempt is not null)
    or exists(select 1 from atum_private.company_member_removal_conversations) then
    raise exception '0286 rollback refused: conversation room lifecycle has live recovery state';
  end if;
end $guard$;

drop function atum.company_room_target_reconciled_v12(uuid,text,uuid,jsonb,jsonb);
alter function atum.company_room_target_reconciled_v12_pre_0286(uuid,text,uuid,jsonb,jsonb)
  rename to company_room_target_reconciled_v12;
drop function atum.company_member_removal_complete(uuid,text,uuid,uuid);
alter function atum.company_member_removal_complete_pre_0286(uuid,text,uuid,uuid)
  rename to company_member_removal_complete;
drop function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb);
alter function atum.company_member_revoke_pre_0286(text,uuid,uuid,uuid,uuid,jsonb)
  rename to company_member_revoke;
drop function atum_private.company_conversation_projection(uuid,uuid,uuid);
alter function atum_private.company_conversation_projection_pre_0286(uuid,uuid,uuid)
  rename to company_conversation_projection;
drop function atum.company_conversation_room_reset_unknown_create_v12(uuid,uuid,uuid,boolean);
drop function atum.company_conversation_room_lifecycle_v12(uuid,text,uuid,jsonb,jsonb);
drop function atum.company_conversation_room_work_v12(uuid,text,uuid,uuid);
drop function atum_private.company_conversation_room_lifecycle_projection_v12(
  atum_private.company_channel_manager,uuid,jsonb,jsonb,atum_private.company_conversation_rooms);

drop table atum_private.company_member_removal_conversations;
alter table atum_private.company_conversation_rooms
  drop constraint company_conversation_room_reset_complete,
  drop constraint company_conversation_room_binding_complete,
  drop column unknown_create_reset_attempt,
  drop column unknown_create_reset_at,
  drop column room_digest,
  drop column create_state,
  drop column attempt;

grant execute on function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb),
  atum.company_member_removal_complete(uuid,text,uuid,uuid),
  atum.company_room_target_reconciled_v12(uuid,text,uuid,jsonb,jsonb) to service_role;

commit;
