-- 0340: publish Bot API transport authority to authenticated user catalogs and make Bot API
-- the default for newly registered external chat apps.
--
-- Existing atum_private.bot_api_apps rows are deliberately untouched. Their audited mode remains
-- authoritative. An app with no Bot API authority row is an existing legacy app and is published
-- as legacy_turn; bot_api_app_register creates only new rows in bot_api mode.
-- Contract: spec/app-catalog/v1.1. Rollback:
-- supabase/rollbacks/0340_app_catalog_transport_mode.down.sql.
begin;

do $$ begin
  if to_regclass('atum_private.bot_api_apps') is null
    or to_regprocedure('atum.app_bot_catalog(uuid)') is null
    or to_regprocedure('atum.bot_api_app_register(uuid)') is null then
    raise exception '0340 refused: app-bot and Bot API predecessors are absent';
  end if;
  if md5((select prosrc from pg_proc where oid='atum.app_bot_catalog(uuid)'::regprocedure))
      is distinct from '65b7eac71a37ae1bfade831fc05c0655'
    or md5((select prosrc from pg_proc where oid='atum.bot_api_app_register(uuid)'::regprocedure))
      is distinct from '737b1eca8a993c93d149d41a77fcd4d6' then
    raise exception '0340 refused: predecessor bodies changed';
  end if;
end $$;

create or replace function atum.app_bot_catalog(p_principal uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not exists(select 1 from atum.principals p where p.id=p_principal and p.kind='human' and p.state='active') then
    raise exception 'matrix_denied' using errcode='42501';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
    'v',1,'slug',b.slug,'user_id',b.matrix_user,'handle',b.handle,'display_name',b.display_name,
    'avatar',jsonb_build_object('url','https://api.atumplatform.com'||b.avatar_path,'sha256',b.avatar_sha256),
    'device_generation',b.device_generation,'device',case when d.published_at is null then null else
      jsonb_build_object('device_id',d.device_id,'ed25519',d.ed25519,'curve25519',d.curve25519) end,
    'state',case when b.state='paused' then 'paused'
      when b.state='acceptance' and not p_principal=any(b.acceptance_principals) then 'starting'
      when b.state='provisioning' or d.published_at is null then 'starting'
      when b.lease_expires_at is null or b.lease_expires_at<=clock_timestamp() or b.session_state='reconciling' then 'unavailable'
      else 'active' end,
    'groups',b.groups_enabled,'consent',case when c.principal is not null and c.revoked_at is null
      and c.disclosure_version=b.disclosure_version then 'accepted' else 'required' end,
    'disclosure_version',b.disclosure_version,'open_route_id',b.open_route,
    'open_shared_memory',(b.slug='moon'),'purchase_route_id',b.purchase_route,
    'guest_enabled',b.guest_enabled,'direct_profile',b.direct_profile,
    'transport_mode',coalesce(api.transport_mode,'legacy_turn')
  ) order by b.slug)
  from atum_private.app_bots b
  join atum_private.app_bot_devices d on d.app_id=b.app_id and d.generation=b.device_generation
  left join atum_private.app_bot_consents c on c.app_id=b.app_id and c.principal=p_principal
  left join atum_private.bot_api_apps api on api.app_id=b.app_id),'[]'::jsonb);
end $$;

create or replace function atum.bot_api_app_register(p_app uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;begin
 if not exists(select 1 from atum.apps x join atum_private.app_bots b on b.app_id=x.id where x.id=p_app and x.status='active') then raise exception 'bot_api_unknown_app' using errcode='22023';end if;
 insert into atum_private.bot_api_apps(app_id,bot_id,transport_mode) values(p_app,p_app,'bot_api') on conflict(app_id) do nothing returning * into a;
 if not found then select * into a from atum_private.bot_api_apps where app_id=p_app;end if;
 return jsonb_build_object('app_id',a.app_id,'bot_id',a.bot_id,'mode',a.transport_mode);end $$;

revoke all on function atum.app_bot_catalog(uuid),atum.bot_api_app_register(uuid)
  from public,anon,authenticated;
grant execute on function atum.app_bot_catalog(uuid),atum.bot_api_app_register(uuid)
  to service_role;

commit;
