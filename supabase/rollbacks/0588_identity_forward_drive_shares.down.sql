begin;
do $$
begin
  if to_regclass('cron.job') is not null and to_regprocedure('cron.unschedule(text)') is not null
    and exists (select 1 from cron.job where jobname = 'atum-drive-share-expiry') then
    perform cron.unschedule('atum-drive-share-expiry');
  end if;
end
$$;
drop trigger drive_share_block_fence on atum.blocks;
drop trigger drive_share_principal_fence on atum.principals;
drop function atum.drive_share_ingress_storage(text,uuid,text),
  atum.drive_share_ingress_check(text,uuid,text), atum.drive_share_list(uuid,text,integer,uuid),
  atum.drive_share_read(uuid,uuid), atum.drive_share_cancel_orphans(integer),
  atum.drive_share_revoke(uuid,uuid,uuid), atum.drive_share_open(uuid,uuid,text,text,jsonb),
  atum.drive_share_confirm(uuid,uuid,jsonb,jsonb), atum.drive_share_prepare(uuid,jsonb,jsonb);
drop function atum_private.drive_share_receipt(atum_private.drive_share_grants,uuid),
  atum_private.drive_share_principal_fence(), atum_private.drive_share_block_fence(), atum_private.drive_share_end(uuid,text),
  atum_private.drive_share_item_scope(uuid,jsonb), atum_private.drive_share_room_matches(jsonb,text,text,text),
  atum_private.drive_share_error(integer,text), atum_private.drive_share_people_live(uuid,uuid),
  atum_private.drive_share_blocked(uuid,uuid), atum_private.drive_share_lock_pair(uuid,uuid),
  atum_private.drive_share_legacy_user(uuid), atum_private.drive_share_legacy_principal(uuid);
drop table atum_private.drive_share_stream_grants, atum_private.drive_share_grants;
commit;
