do $$ begin
  if exists(select 1 from atum.look_pack_versions where source<>'seed')
    or exists(select 1 from atum.look_assets where stored_at is not null)
    or exists(select 1 from storage.objects where bucket_id='look-assets') then
    raise exception '0318 rollback refused: look packs or stored assets exist' using errcode='55000';
  end if;
end $$;

drop function if exists atum.look_pack_pending_reviews();
drop function if exists atum.look_pack_status(text,uuid,text);
drop function if exists atum.look_asset_resolve(text);
drop function if exists atum.look_gallery();
drop function if exists atum.look_pack_for_apps(uuid[]);
drop function if exists atum.look_pack_withdraw(text,uuid);
drop function if exists atum.look_pack_review(text,uuid,integer,text,text);
drop function if exists atum.look_pack_submit(text,text,uuid,text,jsonb,jsonb,text[],text[],boolean);
drop function if exists atum.look_asset_register(text,jsonb);
alter table atum.look_packs drop constraint if exists look_packs_current_version_fk;
drop trigger if exists look_pack_versions_immutable on atum.look_pack_versions;
drop function if exists atum_private.look_pack_version_guard();
drop function if exists atum_private.look_pack_sha_array_valid(text[],integer);
drop function if exists atum_private.look_pack_published_digests(jsonb,boolean);
drop table atum.look_pack_versions;
drop table atum.look_asset_approvals;
drop table atum.look_asset_variants;
drop table atum.look_assets;
drop table atum.look_packs;
delete from storage.buckets where id='look-assets';
