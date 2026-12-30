-- 0649: Declared turn-outcome policy and shared-memory flag on atum_private.app_bots
-- (Plug-and-Play Platform Architecture Wave A, Slice A1, PR 2).
--
-- 1. Four server-owned policy columns on atum_private.app_bots:
--    - open_shared_memory: replaces `b.slug='moon'` in atum.app_bot_catalog.
--    - safe_retry_codes: closed pre-execution retry code set (`turn_busy`, `busy`), matching
--      A1 PR 1's `botPolicy()` reader in apps/shell/src/lib/app-bots/host.ts.
--    - canonical_retrieval: declares whether canonical reply retrieval is enabled for the bot.
--    - outcome_actions: closed map from BotOutcomeCode to BotOutcomeActionKind, matching
--      A1 PR 1's `BOT_OUTCOME_CODES` and `BOT_OUTCOME_ACTION_KINDS` in outcomes.ts, replacing
--      every `b.slug='skinexa'` and `b.slug='moon'` branch in atum.app_bot_turn_outcome.
-- 2. Backfills seeded bots (`moon`, `andy`, `skinexa`) to preserve exact pre-0649 behavior;
--    every other bot (enrolled or dormant) takes the safe empty defaults.
-- 3. Three redefinitions behind strict predecessor-hash guards (the 0629 pattern):
--    - atum.app_bot_host_bots (0629): projects the four new policy keys on every bot entry
--      while preserving the null-safe left join on atum_private.bot_api_apps.
--    - atum.app_bot_catalog (0629): projects `open_shared_memory` from `b.open_shared_memory`
--      with the exact same 18-key public descriptor shape.
--    - atum.app_bot_turn_outcome (0266): resolves `action` from `b.outcome_actions` plus the
--      shared defaults (`needs_setup`, `groups_unavailable`, `needs_intake`, `allowance_exhausted`)
--      with zero slug hardcoding.
--
-- Client trust: every new column, check validator, and function grant is server-owned; zero
-- anon or authenticated grants. A1 PR 1 (reader with frozen legacy fallback) shipped before 0649.
-- Rollback: supabase/rollbacks/0649_app_bot_policy_columns.down.sql restores the exact three
-- predecessor bodies while keeping the four additive columns; A1 PR 1's reader keeps working,
-- and re-running this file after that rollback cleanly re-applies the three bodies.
begin;
set local lock_timeout='5s';

do $$ begin
  if to_regclass('atum_private.app_bots') is null
    or to_regclass('atum_private.app_bot_devices') is null
    or to_regclass('atum_private.app_bot_turns') is null
    or to_regclass('atum_private.bot_api_apps') is null
    or to_regprocedure('atum.app_bot_host_bots(uuid,text)') is null
    or to_regprocedure('atum.app_bot_catalog(uuid)') is null
    or to_regprocedure('atum.app_bot_turn_outcome(uuid,text,text,text)') is null then
    raise exception '0649 refused: app-bot predecessors are absent';
  end if;
  if md5((select prosrc from pg_proc where oid='atum.app_bot_host_bots(uuid,text)'::regprocedure))
      is distinct from '55675cb57515cbd0f8c5251ed17e4a02'
    or md5((select prosrc from pg_proc where oid='atum.app_bot_catalog(uuid)'::regprocedure))
      is distinct from 'd111d12c560b22277ec6f92a92d46b79'
    or md5((select prosrc from pg_proc where oid='atum.app_bot_turn_outcome(uuid,text,text,text)'::regprocedure))
      is distinct from '3aa368d38e07de88b6b1f94b23534d32' then
    raise exception '0649 refused: predecessor bodies changed';
  end if;
end $$;

-- Closed pre-execution refusal allowlist matching apps/shell/src/lib/app-bots/host.ts (`safeRetryCodes`).
create or replace function atum_private.app_bot_safe_retry_codes_valid(p_codes text[]) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case
    when p_codes is null or coalesce(array_ndims(p_codes),1)<>1 or cardinality(p_codes)>64 then false
    else not exists(select 1 from unnest(p_codes) c where c is null or c not in ('turn_busy','busy'))
      and (select count(distinct c) from unnest(p_codes) c)=cardinality(p_codes)
  end
$$;

-- Closed outcome-code and action-kind sets matching apps/shell/src/lib/app-bots/outcomes.ts
-- (`BOT_OUTCOME_CODES` and `BOT_OUTCOME_ACTION_KINDS`).
create or replace function atum_private.app_bot_outcome_actions_valid(p_actions jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case
    when p_actions is null or jsonb_typeof(p_actions)<>'object' then false
    else not exists(
      select 1 from jsonb_each(p_actions) item
      where item.key not in (
        'needs_setup','link_pending','needs_intake','allowance_exhausted',
        'guest_limit_reached','quota_unavailable','busy','rate_limited',
        'app_unavailable','app_timeout','outcome_unknown','missed_while_offline',
        'sent_before_link','groups_unavailable','superseded','conflict'
      )
      or jsonb_typeof(item.value)<>'string'
      or (item.value #>> '{}') not in (
        'connect_account','retry_later','wait','acknowledge_unknown',
        'open_setup','open_app_route','open_bot_dm'
      )
    )
  end
$$;

alter table atum_private.app_bots
  add column if not exists open_shared_memory boolean not null default false,
  add column if not exists safe_retry_codes text[] not null default '{}'
    constraint app_bots_safe_retry_codes_check check (atum_private.app_bot_safe_retry_codes_valid(safe_retry_codes)),
  add column if not exists canonical_retrieval boolean not null default false,
  add column if not exists outcome_actions jsonb not null default '{}'::jsonb
    constraint app_bots_outcome_actions_check check (atum_private.app_bot_outcome_actions_valid(outcome_actions));

-- Seed backfill matching the exact pre-0649 runtime policy and frozen legacy table.
update atum_private.app_bots
  set open_shared_memory=true,
      safe_retry_codes=array['turn_busy'],
      canonical_retrieval=true,
      outcome_actions='{"app_timeout":"open_app_route"}'::jsonb
  where slug='moon';
update atum_private.app_bots
  set safe_retry_codes=array['busy'],
      canonical_retrieval=true
  where slug='andy';
update atum_private.app_bots
  set outcome_actions='{"guest_limit_reached":"connect_account","quota_unavailable":"retry_later","busy":"wait","outcome_unknown":"acknowledge_unknown"}'::jsonb
  where slug='skinexa';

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
      'open_shared_memory',b.open_shared_memory,'safe_retry_codes',to_jsonb(b.safe_retry_codes),
      'canonical_retrieval',b.canonical_retrieval,'outcome_actions',b.outcome_actions,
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
    'open_shared_memory',b.open_shared_memory,'purchase_route_id',b.purchase_route,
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
declare b atum_private.app_bots; t atum_private.app_bot_turns; state_value text; code text; declared_action text; action jsonb;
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
  declared_action:=case when code is not null then b.outcome_actions->>code else null end;
  action:=case declared_action
    when 'connect_account' then jsonb_build_object('kind','connect_account','app',b.slug)
    when 'retry_later' then jsonb_build_object('kind','retry_later')
    when 'wait' then jsonb_build_object('kind','wait')
    when 'acknowledge_unknown' then jsonb_build_object('kind','acknowledge_unknown')
    when 'open_setup' then jsonb_build_object('kind','open_setup','app',b.slug)
    when 'open_app_route' then jsonb_build_object('kind','open_app_route','app',b.slug,'route_id',
      case when code='allowance_exhausted' then b.purchase_route else 'chat' end)
    when 'open_bot_dm' then jsonb_build_object('kind','open_bot_dm','app',b.slug)
    else case
      when code='needs_setup' then jsonb_build_object('kind','open_setup','app',b.slug)
      when code='groups_unavailable' then jsonb_build_object('kind','open_bot_dm','app',b.slug)
      when code='needs_intake' then jsonb_build_object('kind','open_app_route','app',b.slug,'route_id','chat')
      when code='allowance_exhausted' then jsonb_build_object('kind','open_app_route','app',b.slug,'route_id',b.purchase_route)
      else null end
    end;
  return jsonb_build_object('profile','atum.app-bot-outcome/1','state',state_value,'code',code,
    'action',action,'locale',coalesce(t.locale,'vi'));
end $$;

revoke all on function atum_private.app_bot_safe_retry_codes_valid(text[]),
  atum_private.app_bot_outcome_actions_valid(jsonb)
  from public,anon,authenticated,service_role;
revoke all on function atum.app_bot_host_bots(uuid,text),
  atum.app_bot_catalog(uuid),
  atum.app_bot_turn_outcome(uuid,text,text,text)
  from public,anon,authenticated;
grant execute on function atum.app_bot_host_bots(uuid,text),
  atum.app_bot_catalog(uuid),
  atum.app_bot_turn_outcome(uuid,text,text,text)
  to service_role;

commit;
