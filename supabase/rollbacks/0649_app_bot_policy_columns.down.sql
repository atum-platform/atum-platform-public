-- Prepared rollback for 0649 (Plug-and-Play Wave A, Slice A1, PR 2): restores the exact
-- predecessor bodies of the three functions 0649 redefines, and nothing else:
--   atum.app_bot_host_bots      -> 0629 body (no open_shared_memory / safe_retry_codes /
--                                             canonical_retrieval / outcome_actions keys)
--   atum.app_bot_catalog        -> 0629 body (`open_shared_memory` computed from `b.slug='moon'`)
--   atum.app_bot_turn_outcome   -> 0266 body (`action` computed from `skinexa`/`moon` slug checks)
-- Kept on purpose: the four additive columns on atum_private.app_bots, their backfill, and both
-- CHECK validator functions. A1 PR 1's `botPolicy()` reader falls back to its frozen legacy table
-- when all four keys are absent, so Shell turns continue working cleanly across rollback.
-- Re-running supabase/migrations/0649_app_bot_policy_columns.sql after this rollback re-applies
-- the three 0649 bodies cleanly.
begin;
set local lock_timeout='5s';

-- Refuse rather than clobber a successor or run twice.
do $$ begin
  if md5((select prosrc from pg_proc where oid='atum.app_bot_host_bots(uuid,text)'::regprocedure))
      is distinct from 'fd60215b3b445ddfe725fdcc02d95a2d'
    or md5((select prosrc from pg_proc where oid='atum.app_bot_catalog(uuid)'::regprocedure))
      is distinct from 'a088fcdcde25eb294d3b7bd69282055e'
    or md5((select prosrc from pg_proc where oid='atum.app_bot_turn_outcome(uuid,text,text,text)'::regprocedure))
      is distinct from '67a1414efc1fda7a747f1eac452856d6' then
    raise exception '0649 rollback refused: successor bodies changed';
  end if;
end $$;

create or replace function atum.app_bot_host_bots(p_host uuid,p_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.app_bot_host_check(p_host,p_digest);
  return jsonb_build_object('profile','atum.app-bots-host/1','bots',(
    select coalesce(jsonb_agg(jsonb_build_object(
      'slug',b.slug,'app_id',b.app_id,'user_id',b.matrix_user,'handle',b.handle,'display_name',b.display_name,
      'avatar',jsonb_build_object('url',b.avatar_path,'sha256',b.avatar_sha256),'device_id',d.device_id,
      'device_generation',b.device_generation,'device_published',d.published_at is not null,'state',b.state,
      'groups_enabled',b.groups_enabled,'retrieval_enabled',b.retrieval_enabled,
      'guest_enabled',b.guest_enabled,'direct_profile',b.direct_profile,
      'group_member',b.group_member,'notice_code_set',b.notice_code_set,
      'transport_mode',api.transport_mode,'bot_id',api.bot_id,
      'issuer',b.issuer,'mas_user',b.mas_user,'session_state',b.session_state,'session_id',b.session_id,
      'session_expires_at',b.session_expires_at,'session_operation_id',b.session_operation_id,
      'session_begun_at',b.session_begun_at,'session_fence',b.session_fence,
      'devices',(select coalesce(jsonb_agg(jsonb_build_object('generation',old.generation,'device_id',old.device_id,
        'ed25519',old.ed25519,'curve25519',old.curve25519,'published_at',old.published_at,'retired_at',old.retired_at)
        order by old.generation),'[]'::jsonb) from atum_private.app_bot_devices old
        where old.app_id=b.app_id and old.published_at is not null)
    ) order by b.slug),'[]'::jsonb)
    from atum_private.app_bots b join atum_private.app_bot_devices d
      on d.app_id=b.app_id and d.generation=b.device_generation
    left join atum_private.bot_api_apps api on api.app_id=b.app_id
  ));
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
  left join atum_private.bot_api_apps api on api.app_id=b.app_id
  where b.matrix_user is not null),'[]'::jsonb);
end $$;

create or replace function atum.app_bot_turn_outcome(p_principal uuid,p_slug text,p_room text,p_event text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; t atum_private.app_bot_turns; state_value text; code text; action jsonb;
begin
  if not exists(select 1 from atum.principals p where p.id=p_principal and p.kind='human' and p.state='active') then
    raise exception 'matrix_denied' using errcode='42501';
  end if;
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  select * into t from atum_private.app_bot_turns
    where app_id=b.app_id and room_id=p_room and event_id=p_event and sender_principal=p_principal;
  if not found then return jsonb_build_object('profile','atum.app-bot-outcome/1','state','none','code',null,'action',null,'locale','vi'); end if;
  state_value:=case when t.state='dispatching' then 'pending' when t.state in ('answered','published') then 'answered'
    when t.state='undeliverable' then 'undeliverable' else 'notice' end;
  code:=case when state_value='answered' then null when state_value='undeliverable' then 'undeliverable' else t.outcome_code end;
  action:=case
    when b.slug='skinexa' and code='guest_limit_reached' then jsonb_build_object('kind','connect_account','app',b.slug)
    when b.slug='skinexa' and code='quota_unavailable' then jsonb_build_object('kind','retry_later')
    when b.slug='skinexa' and code='busy' then jsonb_build_object('kind','wait')
    when b.slug='skinexa' and code='outcome_unknown' then jsonb_build_object('kind','acknowledge_unknown')
    when code='needs_setup' then jsonb_build_object('kind','open_setup','app',b.slug)
    when code='groups_unavailable' then jsonb_build_object('kind','open_bot_dm','app',b.slug)
    when code='needs_intake' or (code='app_timeout' and b.slug='moon') then
      jsonb_build_object('kind','open_app_route','app',b.slug,'route_id','chat')
    when code='allowance_exhausted' then jsonb_build_object('kind','open_app_route','app',b.slug,'route_id',b.purchase_route)
    else null end;
  return jsonb_build_object('profile','atum.app-bot-outcome/1','state',state_value,'code',code,
    'action',action,'locale',coalesce(t.locale,'vi'));
end $$;

revoke all on function atum.app_bot_host_bots(uuid,text),
  atum.app_bot_catalog(uuid),
  atum.app_bot_turn_outcome(uuid,text,text,text)
  from public,anon,authenticated;
grant execute on function atum.app_bot_host_bots(uuid,text),
  atum.app_bot_catalog(uuid),
  atum.app_bot_turn_outcome(uuid,text,text,text)
  to service_role;

commit;
