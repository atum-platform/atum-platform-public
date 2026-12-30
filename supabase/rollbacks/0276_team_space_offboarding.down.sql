begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regprocedure('atum.company_member_revoke_pre_0276(text,uuid,uuid,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_channel_room_controller_pre_0276(uuid,text,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum_private.company_channel_context_pre_0276(uuid,text,uuid,uuid)') is null
    or to_regprocedure('atum_private.company_channel_mapped_pre_0276(uuid,uuid)') is null then
    raise exception '0276 rollback refused: predecessor state missing';
  end if;
end $guard$;

drop function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb);
drop function atum.company_channel_room_controller(uuid,text,uuid,uuid,jsonb);
drop function atum_private.company_channel_context(uuid,text,uuid,uuid);
drop function atum_private.company_channel_mapped(uuid,uuid);

alter function atum.company_member_revoke_pre_0276(text,uuid,uuid,uuid,uuid,jsonb)
  rename to company_member_revoke;
alter function atum.company_channel_room_controller_pre_0276(uuid,text,uuid,uuid,jsonb)
  rename to company_channel_room_controller;
alter function atum_private.company_channel_context_pre_0276(uuid,text,uuid,uuid)
  rename to company_channel_context;
alter function atum_private.company_channel_mapped_pre_0276(uuid,uuid)
  rename to company_channel_mapped;

grant execute on function
  atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb),
  atum.company_channel_room_controller(uuid,text,uuid,uuid,jsonb)
  to service_role;

commit;
