begin;

do $$
begin
  if to_regclass('atum_private.app_bot_start_requests') is not null
    and exists(select 1 from atum_private.app_bot_start_requests) then
    raise exception '0287 rollback refused: app-bot Start requests exist';
  end if;
end $$;

drop function if exists atum.prune_app_bot_start_requests(interval,integer);
drop function if exists atum.app_bot_start(uuid,text,uuid,text,text);
drop function if exists atum_private.app_bot_start_availability(uuid,text);
drop table if exists atum_private.canonical_room_replacements;
drop table if exists atum_private.app_bot_start_requests;

commit;
