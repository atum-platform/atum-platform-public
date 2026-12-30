-- Account connections C3: registry projection and the Mac's catalog of plan models.
begin;
set local lock_timeout='5s';

do $migration$
begin
  if (select md5(prosrc) from pg_proc
      where oid=to_regprocedure('atum.device_service_work_subscription_report(uuid,jsonb)'))
    is distinct from '91326eaf44bd297229731df57a7dd580' then
    raise exception '0539 predecessor drift: atum.device_service_work_subscription_report(uuid,jsonb)';
  end if;
end $migration$;

create function atum_private.account_plan_models_ok(p_models jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case when jsonb_typeof(p_models)='array' then
    jsonb_array_length(p_models)<=16
    and not exists (
      select 1 from jsonb_array_elements(p_models) m
      where case when jsonb_typeof(m)='object' then
        jsonb_typeof(m->'id') is distinct from 'string'
        or jsonb_typeof(m->'displayName') is distinct from 'string'
        or (m-'id'-'displayName') <> '{}'::jsonb
        or m->>'id' !~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'
        or m->>'displayName' !~ '^[A-Za-z0-9][A-Za-z0-9 ._()/+:-]{0,119}$'
      else true end
    )
    and jsonb_array_length(p_models)=(select count(distinct m->>'id') from jsonb_array_elements(p_models) m)
  else false end
$$;
revoke all on function atum_private.account_plan_models_ok(jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

alter table atum_private.work_subscription_facts
  drop constraint work_subscription_facts_provider_check,
  add constraint work_subscription_facts_provider_check check (provider in ('codex','claude','antigravity')),
  add column models jsonb not null default '[]',
  add constraint work_subscription_facts_models_check check
    (atum_private.account_plan_models_ok(models) and (state='connected' or models='[]'::jsonb));

create table atum_private.account_tool_connections (
  owner uuid not null references atum.principals(id) on delete cascade,
  name text not null check (name ~ '^[a-z0-9][a-z0-9-]{0,62}$'),
  url text not null check (length(url)<=2048 and url ~ '^https://[^/@?#[:space:]]+(/[^?#[:space:]]*)?$'),
  state text not null check (state in ('connected','needs_attention','not_connected')),
  primary key (owner,name)
);
alter table atum_private.account_tool_connections enable row level security;
revoke all on atum_private.account_tool_connections
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- Keep the 0529 owner/device/epoch checks, ordering and reply. Old clients can omit models.
create or replace function atum.device_service_work_subscription_report(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services; w atum_private.work_routes; f atum_private.work_subscription_facts; v_epoch integer; v_observed bigint; v_state text; v_provider text; v_models jsonb;
  v_now_ms bigint:=floor(extract(epoch from clock_timestamp())*1000);
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_subscription_report'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','deviceServiceId','accountId','routeEpoch','provider','state','observedAt','models'))
    or not atum_private.work_uuid_ok(p_input->>'deviceServiceId') or coalesce(p_input->>'accountId','') is distinct from p_owner::text
    or jsonb_typeof(p_input->'provider') is distinct from 'string' or p_input->>'provider' not in ('codex','claude','antigravity')
    or jsonb_typeof(p_input->'state') is distinct from 'string' or coalesce(p_input->>'state','') not in ('connected','disconnected')
    or jsonb_typeof(p_input->'routeEpoch') is distinct from 'number' or coalesce(p_input->>'routeEpoch','') !~ '^[1-9][0-9]{0,8}$'
    or jsonb_typeof(p_input->'observedAt') is distinct from 'number' or coalesce(p_input->>'observedAt','') !~ '^[0-9]{1,15}$'
    or (p_input ? 'models' and (not atum_private.account_plan_models_ok(p_input->'models')
      or (p_input->>'state'='disconnected' and p_input->'models'<>'[]'::jsonb)))
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_epoch:=(p_input->>'routeEpoch')::integer; v_observed:=(p_input->>'observedAt')::bigint; v_state:=p_input->>'state';
  v_provider:=p_input->>'provider'; v_models:=p_input->'models';
  -- A report time from the future (beyond the contract's 60 s of skew) would pin the order and shut out every honest report after it.
  if v_observed>v_now_ms+60000 then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into d from atum_private.device_services where device_service_id=(p_input->>'deviceServiceId')::uuid and owner_principal=p_owner for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if d.state<>'active' then raise exception 'matrix_denied' using detail='revoked'; end if;
  select * into w from atum_private.work_routes where device_service_id=d.device_service_id for update;
  if not found then raise exception 'matrix_not_found' using detail='not_enrolled'; end if;
  if v_epoch<w.route_epoch then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_epoch'; end if;
  -- After a key rotation nothing is recorded until the Mac enrolls again (the fact would describe a Mac the platform no longer trusts).
  if w.enrollment_epoch<>d.enrollment_epoch then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_enrollment'; end if;
  select * into f from atum_private.work_subscription_facts where device_service_id=d.device_service_id and provider=v_provider for update;
  -- Forward only by the Mac's own time: an older or equal report is acknowledged as recorded and changes nothing (a retried request).
  if not found then
    insert into atum_private.work_subscription_facts(device_service_id,provider,state,observed_ms,models)
      values (d.device_service_id,v_provider,v_state,v_observed,coalesce(v_models,'[]'))
      returning * into f;
  elsif v_observed>f.observed_ms then
    update atum_private.work_subscription_facts set state=v_state,observed_ms=v_observed,recorded_at=clock_timestamp(),
      models=case when v_state='disconnected' then '[]'::jsonb else coalesce(v_models,f.models) end
      where device_service_id=d.device_service_id and provider=v_provider returning * into f;
  elsif v_observed=f.observed_ms and v_state is distinct from f.state and v_state='disconnected' then
    -- At equal time a disconnect beats a connect: the safe reading of a tie.
    update atum_private.work_subscription_facts set state=v_state,recorded_at=clock_timestamp(),models='[]'
      where device_service_id=d.device_service_id and provider=v_provider returning * into f;
  end if;
  perform atum_private.work_epoch_advance(d.device_service_id,v_epoch);
  return jsonb_build_object('deviceServiceId',d.device_service_id,'provider',v_provider,'state',f.state,'observedAt',f.observed_ms,
    'recordedAt',floor(extract(epoch from f.recorded_at)*1000)::bigint);
end $$;

-- Service-only, like the existing Work owner read. Shell binds the authenticated owner.
create function atum.account_connections(p_owner uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not exists (select 1 from atum.principals p where p.id=p_owner and p.kind='human' and p.state='active') then
    raise exception 'matrix_denied';
  end if;

  return (
    with plan_facts as (
      select f.provider, f.device_service_id, f.observed_ms, f.recorded_at, f.models,
        case when d.display_name ~ '[@[:cntrl:]]' then 'Mac' else d.display_name end display_name,
        f.recorded_at < statement_timestamp() - interval '86400 seconds' as stale
      from atum_private.device_services d
      join atum_private.work_routes w on w.device_service_id=d.device_service_id and w.enrollment_epoch=d.enrollment_epoch
      join atum_private.work_subscription_facts f on f.device_service_id=d.device_service_id
      where d.owner_principal=p_owner and d.state='active' and f.state='connected'
    ), plan_devices as (
      select provider, jsonb_agg(jsonb_build_object(
        'deviceServiceId',device_service_id, 'displayName',display_name,
        'status',case when stale then 'stale' else 'connected' end, 'observedAt',observed_ms
      ) order by stale,display_name,device_service_id) devices
      from plan_facts group by provider
    ), preferred_models as (
      select distinct on (f.provider,m.value->>'id') f.provider, m.value, m.ordinality
      from plan_facts f cross join lateral jsonb_array_elements(f.models) with ordinality m
      order by f.provider,m.value->>'id',f.stale,f.recorded_at desc,f.device_service_id
    ), plan_models as (
      select provider, jsonb_agg(value order by ordinality,value->>'id') models
      from preferred_models group by provider
    ), cloud_connections as (
      select 'opencode_go' id, 'apiKey' kind,
        case when c.state='connected' then 'connected' else 'not_connected' end status, 'direct' chat,
        coalesce((select jsonb_agg(jsonb_build_object('id',m.model,'displayName',m.display_name) order by m.sort_order,m.model)
          from atum_private.provider_connection_models m where m.provider='opencode_go' and m.active),'[]') models
      from (select 1) singleton
      left join atum_private.provider_connections c on c.owner=p_owner and c.provider='opencode_go'
      union all
      select 'google','integration',
        case g.state when 'ready' then case when atum_private.google_data_allowed(p_owner,'google') then 'connected' else 'needs_attention' end
          when 'attention' then 'needs_attention' when 'revoking' then 'needs_attention' else 'not_connected' end,'none',null
      from (select 1) singleton left join atum_private.google_connections g on g.owner=p_owner
      union all
      select 'owner_chats','tools','connected','none',null
      union all
      select 'drive','integration',
        case d.state when 'active' then 'connected' when 'provisioning' then 'needs_attention'
          when 'suspended' then 'needs_attention' else 'not_connected' end,'none',null
      from (select 1) singleton left join atum_private.drive_mappings d on d.principal=p_owner
      union all
      select 'home_hub:'||h.name,'tools',h.state,'none',null
      from atum_private.account_tool_connections h where h.owner=p_owner
      union all
      select 'app:'||a.slug,'app','connected','none',null
      from atum.app_installations i join atum.apps a on a.id=i.app_id
      where i.principal=p_owner and i.status='active'
    ), connections as (
      select p.id, jsonb_build_object(
        'id',p.id,'kind','plan','provider',p.id,'custody','device',
        'status',case when d.devices is null then 'not_connected' else 'connected' end,
        'devices',coalesce(d.devices,'[]'),'models',coalesce(m.models,'[]'),
        'reach',jsonb_build_object('chat',case when d.devices is null then 'none' else 'relay' end,
          'work','native','agents','all')
      ) as entry
      from (values ('codex'),('claude'),('antigravity')) p(id)
      left join plan_devices d on d.provider=p.id
      left join plan_models m on m.provider=p.id
      union all
      select id,jsonb_build_object(
        'id',id,'kind',kind,'provider',id,'custody','cloud','status',status,
        'reach',jsonb_build_object('chat',chat,'work','none','agents','all')
      ) || case when models is null then '{}'::jsonb else jsonb_build_object('models',models) end
      from cloud_connections
    )
    select jsonb_build_object('profile','atum.account-connections/1','connections',jsonb_agg(entry order by id))
    from connections
  );
end $$;
revoke all on function atum.account_connections(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.account_connections(uuid) to service_role;

commit;
