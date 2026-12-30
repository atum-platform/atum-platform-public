-- Foreground OpenCode Go on the owner's Mac; the cloud opencode_go connection is independent.
begin;
set local lock_timeout='5s';

create function atum_private.work_opencode_go_model_ok(p_model text) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select coalesce(p_model ~ '^opencode-go/[A-Za-z0-9][A-Za-z0-9._-]{0,187}$',false)
$$;

-- Called after the existing account_plan_models_ok shape check, so only the provider-specific IDs need validation here.
create function atum_private.work_opencode_go_models_ok(p_models jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select not exists (select 1 from jsonb_array_elements(p_models) m
    where not atum_private.work_opencode_go_model_ok(m->>'id'))
$$;

alter table atum_private.work_subscription_facts
  drop constraint work_subscription_facts_provider_check,
  add constraint work_subscription_facts_provider_check check (provider in ('codex', 'claude', 'antigravity', 'opencode-go'));
alter table atum_private.work_consents
  drop constraint work_consents_provider_check,
  add constraint work_consents_provider_check check (provider in ('codex', 'claude', 'antigravity', 'opencode-go'));
alter table atum_private.work_consent_events
  drop constraint work_consent_events_provider_check,
  add constraint work_consent_events_provider_check check (provider in ('codex', 'claude', 'antigravity', 'opencode-go'));

alter table atum_private.work_subscription_facts add constraint work_subscription_facts_opencode_go_models
  check (provider<>'opencode-go' or atum_private.work_opencode_go_models_ok(models));
alter table atum_private.work_consents add constraint work_consents_opencode_go_foreground
  check (provider<>'opencode-go' or not also_when_scheduled);
alter table atum_private.work_consent_events add constraint work_consent_events_opencode_go_foreground
  check (provider<>'opencode-go' or not also_when_scheduled);

alter table atum_private.matrix_model_choices drop constraint work_selection_shape;
alter table atum_private.matrix_model_choices add constraint work_selection_shape check (
  work_selection is null or coalesce((jsonb_typeof(work_selection)='object'
    and work_selection ?& array['provider','plan','model']
    and work_selection - array['provider','plan','model','effort','deviceServiceId']='{}'::jsonb
    and work_selection->>'provider'='atum-work' and work_selection->>'plan' in ('codex', 'claude', 'antigravity', 'opencode-go')
    and (not (work_selection ? 'effort') or work_selection->>'effort' in ('low', 'medium', 'high'))
    and (work_selection->>'plan'<>'opencode-go' or
      (not (work_selection ? 'effort') and atum_private.work_opencode_go_model_ok(work_selection->>'model')))
    and (not (work_selection ? 'deviceServiceId') or (jsonb_typeof(work_selection->'deviceServiceId')='string'
      and work_selection->>'deviceServiceId' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'))
    and jsonb_typeof(work_selection->'model')='string' and length(work_selection->>'model') between 1 and 200),false));

-- Mac reports share the existing owner, enrollment and observed-time fences.

create or replace function atum.device_service_work_subscription_report(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services; w atum_private.work_routes; f atum_private.work_subscription_facts; v_epoch integer; v_observed bigint; v_state text; v_provider text; v_models jsonb;
  v_now_ms bigint:=floor(extract(epoch from clock_timestamp())*1000);
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_subscription_report'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','deviceServiceId','accountId','routeEpoch','provider','state','observedAt','models'))
    or not atum_private.work_uuid_ok(p_input->>'deviceServiceId') or coalesce(p_input->>'accountId','') is distinct from p_owner::text
    or jsonb_typeof(p_input->'provider') is distinct from 'string' or p_input->>'provider' not in ('codex','claude','antigravity','opencode-go')
    or jsonb_typeof(p_input->'state') is distinct from 'string' or coalesce(p_input->>'state','') not in ('connected','disconnected')
    or jsonb_typeof(p_input->'routeEpoch') is distinct from 'number' or coalesce(p_input->>'routeEpoch','') !~ '^[1-9][0-9]{0,8}$'
    or jsonb_typeof(p_input->'observedAt') is distinct from 'number' or coalesce(p_input->>'observedAt','') !~ '^[0-9]{1,15}$'
    or (p_input ? 'models' and (not atum_private.account_plan_models_ok(p_input->'models')
      or (p_input->>'state'='disconnected' and p_input->'models'<>'[]'::jsonb)))
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_epoch:=(p_input->>'routeEpoch')::integer; v_observed:=(p_input->>'observedAt')::bigint; v_state:=p_input->>'state';
  v_provider:=p_input->>'provider'; v_models:=p_input->'models';
  if v_provider='opencode-go' then
    v_models:=coalesce(v_models,'[]'::jsonb);
    if not atum_private.work_opencode_go_models_ok(v_models) then
      raise exception 'matrix_invalid' using detail='invalid';
    end if;
  end if;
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

create or replace function atum.device_service_work_consent_set(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_provider text := p_input->>'provider'; c atum_private.work_consents; v_agents uuid[]; v_devices uuid[]; v_sched boolean; v_new_agents uuid[]; v_new_devices uuid[]; v_rev bigint;
  v_item jsonb; v_all boolean := coalesce(p_input->'agents'='"all"'::jsonb,false);
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_consent_set'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','provider','agents','devices','alsoWhenScheduled'))
    or jsonb_typeof(p_input->'provider') is distinct from 'string' or v_provider not in ('codex', 'claude', 'antigravity', 'opencode-go')
    or not (v_all or case when jsonb_typeof(p_input->'agents')='array' then jsonb_array_length(p_input->'agents') between 1 and 256 else false end)
    or jsonb_typeof(p_input->'devices') is distinct from 'array' or jsonb_array_length(p_input->'devices') not between 1 and 32
    or jsonb_typeof(p_input->'alsoWhenScheduled') is distinct from 'boolean'
    or (v_provider='opencode-go' and p_input->'alsoWhenScheduled'='true'::jsonb)
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  for v_item in select value from jsonb_array_elements(case when v_all then '[]'::jsonb else p_input->'agents' end) loop
    if jsonb_typeof(v_item) is distinct from 'string' or not atum_private.work_uuid_ok(v_item #>> '{}') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  end loop;
  for v_item in select value from jsonb_array_elements(p_input->'devices') loop
    if jsonb_typeof(v_item) is distinct from 'string' or not atum_private.work_uuid_ok(v_item #>> '{}') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  end loop;
  select array_agg(x::uuid order by x) into v_agents from jsonb_array_elements_text(case when v_all then '[]'::jsonb else p_input->'agents' end) x;
  select array_agg(x::uuid order by x) into v_devices from jsonb_array_elements_text(p_input->'devices') x;
  if cardinality(v_agents)<>(select count(distinct a) from unnest(v_agents) a) or cardinality(v_devices)<>(select count(distinct d) from unnest(v_devices) d)
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_agents:=coalesce(v_agents,'{}'::uuid[]);
  v_sched:=(p_input->>'alsoWhenScheduled')::boolean;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  -- Only the owner's own active, entitled assistants and active Macs with a Work route can be named: no foreign id, no stranger, no revoked Mac.
  if exists(select 1 from unnest(v_agents) a where not exists(select 1 from atum_private.work_entitled(p_owner) e where e=a))
    then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if exists(select 1 from unnest(v_devices) x where not exists(select 1 from atum_private.device_services d join atum_private.work_routes w on w.device_service_id=d.device_service_id
      where d.device_service_id=x and d.owner_principal=p_owner and d.state='active'))
    then raise exception 'matrix_denied' using detail='unknown_device'; end if;
  select * into c from atum_private.work_consents where owner=p_owner and provider=v_provider for update;
  -- The same scope again (a retried request) changes nothing: the record keeps the time it was granted.
  if found and c.state='on' and c.all_owner_agents=v_all and c.agents=v_agents and c.devices=v_devices and c.also_when_scheduled=v_sched then
    return atum_private.work_consent_record(p_owner,v_provider);
  end if;
  v_rev:=coalesce(c.revision,0)+1;
  insert into atum_private.work_consents(owner,provider,state,agents,devices,also_when_scheduled,revision,granted_at,revoked_at,all_owner_agents)
    values (p_owner,v_provider,'on',v_agents,v_devices,v_sched,v_rev,clock_timestamp(),null,v_all)
    on conflict (owner,provider) do update set all_owner_agents=excluded.all_owner_agents,state='on',agents=excluded.agents,devices=excluded.devices,also_when_scheduled=excluded.also_when_scheduled,
      revision=excluded.revision,granted_at=excluded.granted_at,revoked_at=null,updated_at=clock_timestamp();
  insert into atum_private.work_consent_events(owner,provider,kind,revision,agents,devices,also_when_scheduled,all_owner_agents) values (p_owner,v_provider,'grant',v_rev,v_agents,v_devices,v_sched,v_all);
  return atum_private.work_consent_record(p_owner,v_provider);
end $$;

create or replace function atum.device_service_work_consent_revoke(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_provider text := p_input->>'provider'; c atum_private.work_consents; v_rev bigint;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_consent_revoke'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','provider'))
    or jsonb_typeof(p_input->'provider') is distinct from 'string' or v_provider not in ('codex', 'claude', 'antigravity', 'opencode-go')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.work_consents where owner=p_owner and provider=v_provider for update;
  -- Idempotent: nothing recorded, or already off, is the answer a revoke wants.
  if found and c.state='off' then return atum_private.work_consent_record(p_owner,v_provider); end if;
  v_rev:=coalesce(c.revision,0)+1;
  if c.owner is null then
    insert into atum_private.work_consents(owner,provider,state,revision,revoked_at)
    values(p_owner,v_provider,'off',v_rev,clock_timestamp());
  end if;
  update atum_private.work_consents set all_owner_agents=false,state='off',agents='{}',devices='{}',also_when_scheduled=false,revision=v_rev,revoked_at=clock_timestamp(),updated_at=clock_timestamp()
    where owner=p_owner and provider=v_provider;
  insert into atum_private.work_consent_events(owner,provider,kind,revision) values (p_owner,v_provider,'revoke',v_rev);
  return atum_private.work_consent_record(p_owner,v_provider);
end $$;

create or replace function atum_private.work_consent_covers(p_owner uuid,p_device uuid,p_agent uuid,p_provider text) returns boolean language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
 select exists(select 1 from atum_private.device_services d
 join atum_private.work_routes w on w.device_service_id=d.device_service_id and w.enrollment_epoch=d.enrollment_epoch
 left join atum_private.work_consents c on c.owner=p_owner and c.provider=p_provider
 left join atum_private.work_agent_state s on s.device_service_id=d.device_service_id and s.agent_principal=p_agent
 where d.device_service_id=p_device and d.owner_principal=p_owner and d.state='active'
 -- Eligibility requires both a personal assistant row and the same active
 -- human owner on the Matrix identity. Company ownership fails that predicate.
 and atum_private.work_agent_eligible(p_owner,p_agent)
 and not coalesce(s.excluded,false)
 and case when c.owner is null then p_provider<>'opencode-go' and coalesce(s.announced,false) and exists(
   select 1 from atum_private.work_subscription_facts f where f.device_service_id=p_device and f.provider=p_provider and f.state='connected')
 else c.state='on' and p_device=any(c.devices) and
   (c.all_owner_agents or (p_agent=any(c.agents) and coalesce(s.announced,false))) end)
$$;

create or replace function atum.device_service_work_subscription_state(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_provider text := coalesce(p_input->>'provider', 'codex');
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_subscription_read'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','provider')) or v_provider not in ('codex', 'claude', 'antigravity', 'opencode-go') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('issuedAt',floor(extract(epoch from clock_timestamp())*1000)::bigint,'consent',atum_private.work_consent_record(p_owner,v_provider),
    'facts',coalesce((select jsonb_agg(jsonb_build_object('deviceServiceId',d.device_service_id,'provider',v_provider,'status',st.status,'observedAt',f.observed_ms,'displayName',d.display_name)
        || case when p_input ? 'provider' and f.models is not null then jsonb_build_object('models',f.models) else '{}'::jsonb end
        order by d.device_service_id)
      from atum_private.device_services d
        join atum_private.work_subscription_facts f on f.device_service_id=d.device_service_id and f.provider=v_provider
        cross join lateral (select atum_private.work_subscription_status(d.device_service_id,v_provider) status) st
      where d.owner_principal=p_owner and d.state='active' and st.status is not null
        and (v_provider<>'opencode-go' or d.rotated_at is null or f.recorded_at>d.rotated_at)),'[]'::jsonb));
end $$;

-- Current enrollment, a nonempty catalog, exact model match when requested, and explicit consent.
-- Stale sign-in facts survive sleep; the live publication is required separately by the picker.
create function atum_private.work_opencode_go_macs(p_owner uuid,p_agent uuid,p_model text)
returns table (device_service_id uuid) language sql stable security invoker
set search_path=pg_catalog,pg_temp as $$
  select f.device_service_id
  from atum_private.work_signed_in_plan_macs(p_owner) f
  where f.plan='opencode-go' and f.models<>'[]'::jsonb
    and atum_private.work_consent_covers(p_owner,f.device_service_id,p_agent,f.plan)
    and (p_model is null or exists(select 1 from jsonb_array_elements(f.models) m where m->>'id'=p_model))
$$;

-- Keep Automatic ordering for legacy plans independent of a new Go-only fact.

create or replace function atum_private.work_mac_order(p_owner uuid) returns table (device_service_id uuid, ord bigint)
language sql stable security invoker set search_path = pg_catalog, pg_temp as $$
  select r.device_service_id, row_number() over (order by r.tier, r.bucket desc, r.created_at, r.device_service_id)
  from (
    select d.device_service_id, d.created_at,
      case when d.display_name ~* '(macbook|laptop|notebook)'
        then case when coalesce(p.keep_awake, false) then 1 else 2 end
        else case when coalesce(p.keep_awake, true) then 0 else 1 end end as tier,
      floor(extract(epoch from greatest(
        coalesce(p.reported_at, 'epoch'::timestamptz),
        coalesce((select max(f.recorded_at) from atum_private.work_subscription_facts f where f.device_service_id = d.device_service_id
          and f.provider <> 'opencode-go'), 'epoch'::timestamptz)
      )) / 3600) as bucket
    from atum_private.device_services d
    left join atum_private.device_service_power p on p.device_service_id = d.device_service_id
    where d.owner_principal = p_owner and d.state = 'active'
  ) r
$$;

create or replace function atum.device_service_work_selection_set(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_agent uuid; v_expected bigint; v_selection jsonb; v_revision bigint; v_stored jsonb; v_device uuid; v_plan text; v_go_devices uuid[];
begin
 if p_input is null or jsonb_typeof(p_input) is distinct from 'object'
   or not (p_input ?& array['operation','agentPrincipal','expectedRevision','selection'])
   or p_input->>'operation' is distinct from 'work_selection_set'
   or p_input-array['operation','agentPrincipal','expectedRevision','selection'] <> '{}'::jsonb
   or jsonb_typeof(p_input->'selection') is distinct from 'object'
   or jsonb_typeof(p_input->'expectedRevision') is distinct from 'number'
   or (p_input->>'expectedRevision') !~ '^[0-9]{1,16}$'
 then raise exception 'matrix_invalid' using detail='invalid'; end if;
 v_agent:=(p_input->>'agentPrincipal')::uuid; v_expected:=(p_input->>'expectedRevision')::bigint;
 if v_expected>9007199254740991 then raise exception 'matrix_invalid' using detail='invalid'; end if;
 v_selection:=p_input->'selection';
 if not (v_selection ?& array['provider','plan','model']) or v_selection-array['provider','plan','model','effort','deviceServiceId'] <> '{}'
   or v_selection->>'provider' is distinct from 'atum-work' or coalesce(v_selection->>'plan','') not in ('codex', 'claude', 'antigravity', 'opencode-go')
   or (v_selection ? 'effort' and coalesce(v_selection->>'effort','') not in ('low', 'medium', 'high'))
   or (v_selection->>'plan'='opencode-go' and
       (v_selection ? 'effort' or not atum_private.work_opencode_go_model_ok(v_selection->>'model')))
   or jsonb_typeof(v_selection->'model') is distinct from 'string' or length(v_selection->>'model') not between 1 and 200
   or (v_selection ? 'deviceServiceId' and (jsonb_typeof(v_selection->'deviceServiceId') not in ('string','null')
     or (jsonb_typeof(v_selection->'deviceServiceId')='string' and not atum_private.work_uuid_ok(v_selection->>'deviceServiceId'))))
 then raise exception 'matrix_invalid' using detail='invalid'; end if;
 v_plan:=v_selection->>'plan';
 perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
 perform atum_private.matrix_model_owned_agent(p_owner,v_agent);
 if v_plan='opencode-go' then
   select array_agg(f.device_service_id) into v_go_devices
   from atum_private.work_opencode_go_macs(p_owner,v_agent,v_selection->>'model') f
   join atum_private.work_t3_mcp_runtime_candidates(p_owner) candidate using (device_service_id);
   if v_go_devices is null then raise exception 'matrix_denied' using detail='plan_not_connected_or_consented'; end if;
 elsif not exists(select 1 from atum_private.device_services d
   join atum_private.work_subscription_facts f on f.device_service_id=d.device_service_id and f.provider=v_selection->>'plan'
   where d.owner_principal=p_owner
     and atum_private.work_agent_eligible(p_owner,v_agent)
     and atum_private.work_subscription_status(d.device_service_id,f.provider) in ('connected','stale')
     and (exists(select 1 from jsonb_array_elements(f.models) m where m->>'id'=v_selection->>'model')
       or (f.provider='codex' and f.models='[]'::jsonb)))
 then raise exception 'matrix_denied' using detail='plan_not_connected_or_consented'; end if;
 select revision, work_selection into v_revision, v_stored from atum_private.matrix_model_choices where owner=p_owner and agent=v_agent for update;
 if coalesce(v_revision,0)<>v_expected then raise exception 'matrix_conflict' using errcode='PT409',detail='selection_revision'; end if;
 -- A named Mac needs consent for this assistant. Go also needs the exact model and a valid relay publication.
 -- The saved fact may be stale while the Mac sleeps.
 if v_selection ? 'deviceServiceId' then
  if jsonb_typeof(v_selection->'deviceServiceId')='null' then
   v_selection:=v_selection-'deviceServiceId';
  else
   v_device:=(v_selection->>'deviceServiceId')::uuid;
   if not exists(select 1 from atum_private.device_services d where d.device_service_id=v_device and d.owner_principal=p_owner and d.state='active'
     and atum_private.work_consent_covers(p_owner,v_device,v_agent,v_plan)
     and (v_plan<>'opencode-go' or v_device=any(v_go_devices)))
   then raise exception 'matrix_invalid' using detail='invalid_field'; end if;
  end if;
 elsif v_stored ? 'deviceServiceId' then
  -- An older client omits the field: the stored Mac stays, unless it can no longer serve the plan the write now names.
  v_device:=(v_stored->>'deviceServiceId')::uuid;
  if exists(select 1 from atum_private.device_services d where d.device_service_id=v_device and d.owner_principal=p_owner and d.state='active'
    and atum_private.work_consent_covers(p_owner,v_device,v_agent,v_plan)
    and (v_plan<>'opencode-go' or v_device=any(v_go_devices)))
  then v_selection:=v_selection||jsonb_build_object('deviceServiceId',v_device); end if;
 end if;
 if exists(select 1 from atum_private.matrix_model_choices where owner=p_owner and agent=v_agent and work_selection=v_selection) then
  return v_selection||jsonb_build_object('revision',v_revision);
 end if;
 if v_revision is null then
  insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest,work_selection)
   select p_owner,v_agent,1,c.alias,c.default_effort,p.policy_digest,v_selection
   from atum_private.matrix_model_policy p join atum_private.matrix_model_catalog c on c.alias='nguyet-thuc' and c.active
   where p.singleton and p.active;
  if not found then raise exception 'model_policy_unavailable'; end if;
  v_revision:=1;
 else
  update atum_private.matrix_model_choices set revision=revision+1,work_selection=v_selection,updated_at=clock_timestamp()
    where owner=p_owner and agent=v_agent returning revision into v_revision;
 end if;
 return v_selection||jsonb_build_object('revision',v_revision);
end $$;

create or replace function atum_private.work_selection_mac_sweep(p_owner uuid) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  update atum_private.matrix_model_choices c
     set work_selection = c.work_selection - 'deviceServiceId', revision = c.revision + 1, updated_at = clock_timestamp()
   where c.owner = p_owner and c.work_selection ? 'deviceServiceId'
     and not exists (
       select 1 from atum_private.device_services d
       where d.device_service_id = (c.work_selection->>'deviceServiceId')::uuid and d.owner_principal = c.owner and d.state = 'active'
         and atum_private.work_consent_covers(c.owner, d.device_service_id, c.agent, c.work_selection->>'plan')
         and (c.work_selection->>'plan'<>'opencode-go' or exists (
           select 1 from atum_private.work_opencode_go_macs(c.owner,c.agent,c.work_selection->>'model') f
           where f.device_service_id=d.device_service_id)));
end $$;

-- Losing the exact catalog entry or replacing the enrollment drops a named Go Mac.
-- The existing consent/device/agent triggers handle other scope changes.
create function atum_private.work_selection_opencode_go_sweep() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_owner uuid;
begin
  select owner_principal into v_owner from atum_private.device_services
    where device_service_id=old.device_service_id;
  update atum_private.matrix_model_choices c
    set work_selection=c.work_selection-'deviceServiceId', revision=c.revision+1, updated_at=clock_timestamp()
    where c.owner=v_owner and c.work_selection->>'plan'='opencode-go'
      and c.work_selection->>'deviceServiceId'=old.device_service_id::text
      and not exists (
        select 1 from atum_private.work_opencode_go_macs(c.owner,c.agent,c.work_selection->>'model') f
        where f.device_service_id=old.device_service_id);
  return null;
end $$;
create trigger work_selection_opencode_go_sweep after update of state,models on atum_private.work_subscription_facts
  for each row when (old.provider='opencode-go' and (old.state is distinct from new.state or old.models is distinct from new.models))
  execute function atum_private.work_selection_opencode_go_sweep();
create trigger work_selection_opencode_go_delete after delete on atum_private.work_subscription_facts
  for each row when (old.provider='opencode-go')
  execute function atum_private.work_selection_opencode_go_sweep();

revoke all on function atum_private.work_opencode_go_model_ok(text),
  atum_private.work_opencode_go_models_ok(jsonb), atum_private.work_opencode_go_macs(uuid,uuid,text),
  atum_private.work_selection_opencode_go_sweep()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- Eligibility and machines are negotiated by the explicit plan list from Shell.

create or replace function atum.device_service_work_plan_eligibility_read(p_owner uuid, p_agent uuid, p_plans text[]) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  eligible boolean;
  can_select boolean;
begin
  perform atum_private.matrix_model_owned_agent(p_owner, p_agent);
  eligible := atum_private.work_agent_eligible(p_owner, p_agent);
  -- Match work_selection_set (0554): only a first choice needs the managed default.
  can_select := exists (
    select 1 from atum_private.matrix_model_choices where owner = p_owner and agent = p_agent
  ) or exists (
    select 1
    from atum_private.matrix_model_policy p join atum_private.matrix_model_catalog c on c.alias='nguyet-thuc' and c.active
    where p.singleton and p.active
  );

  return (
    with connected_facts as (
      select f.plan, f.device_service_id, f.models, f.recorded_at,
             case when f.plan='opencode-go' then exists (
               select 1 from atum_private.work_t3_mcp_runtime_candidates(p_owner) candidate
               where candidate.device_service_id=f.device_service_id
                 and atum_private.work_consent_covers(p_owner,f.device_service_id,p_agent,f.plan)
             ) else coalesce(publication.unexpired, false) end as published
      from atum_private.work_signed_in_plan_macs(p_owner) f
      left join atum_private.work_t3_mcp_publications(p_owner) publication using (device_service_id)
      where eligible and f.plan = any(p_plans)
    ), preferred_models as (
      select distinct on (f.plan, m.value->>'id') f.plan,
        m.value->>'id' as id, m.value->>'displayName' as display_name
      from connected_facts f cross join lateral jsonb_array_elements(f.models) m
      where can_select and f.published
      order by f.plan, m.value->>'id', f.recorded_at desc, f.device_service_id
    ), model_lists as (
      select plan, jsonb_agg(jsonb_build_object('id', id, 'displayName', display_name) order by id) as models
      from preferred_models group by plan
    )
    select jsonb_build_object('plans', coalesce(jsonb_agg(jsonb_build_object(
      'plan', p.plan,
      'status', case
        when not eligible then 'unavailable'
        when m.models is not null then 'selectable'
        when exists (select 1 from connected_facts f where f.plan = p.plan) then 'unavailable'
        else 'connect'
      end,
      'models', coalesce(m.models, '[]'::jsonb)
    ) order by p.ordinality), '[]'::jsonb))
    from unnest(p_plans) with ordinality p(plan, ordinality)
    left join model_lists m on m.plan = p.plan
  );
end $$;

create or replace function atum.device_service_work_plan_machines_read(p_owner uuid, p_agent uuid, p_plans text[]) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare eligible boolean;
begin
  perform atum_private.matrix_model_owned_agent(p_owner, p_agent);
  eligible := atum_private.work_agent_eligible(p_owner, p_agent);
  return (
    select jsonb_build_object('plans', coalesce(jsonb_agg(jsonb_build_object(
      'plan', p.plan, 'machines', coalesce(ml.machines, '[]'::jsonb)) order by p.ordinality), '[]'::jsonb))
    from unnest(p_plans) with ordinality p(plan, ordinality)
    left join (
      select f.plan, to_jsonb((array_agg(f.device_service_id order by o.ord))[1:16]) as machines
      from atum_private.work_signed_in_plan_macs(p_owner) f
      join atum_private.work_mac_order(p_owner) o on o.device_service_id = f.device_service_id
      where eligible and f.plan = any(p_plans)
        and atum_private.work_consent_covers(p_owner, f.device_service_id, p_agent, f.plan)
        and (f.plan<>'opencode-go' or (f.models<>'[]'::jsonb and exists (
          select 1 from atum_private.work_t3_mcp_runtime_candidates(p_owner) candidate
          where candidate.device_service_id=f.device_service_id)))
      group by f.plan
    ) ml on ml.plan = p.plan
  );
end $$;

-- The 1.3 feed stays strict. Shell opts into the fourth plan by forwarding contract 1.6.

create or replace function atum.device_service_work_sync_pull_13(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_page jsonb; v_opencode_go boolean := p_input->>'contract'='1.6';
begin
 if p_input->>'contract' is distinct from '1.3' and not coalesce(v_opencode_go,false) then raise exception 'matrix_invalid' using detail='invalid'; end if;
 v_page:=atum.device_service_work_sync_pull_12(p_owner,jsonb_set(p_input-'planConsent','{contract}','"1.2"'));
 if p_input->'planConsent' = 'true'::jsonb then
   v_page:=v_page||jsonb_build_object('planConsents', (
     select jsonb_agg(jsonb_build_object(
       'provider',p.plan,
       'state',case when f.state='connected' and e.agents<>'[]'::jsonb then 'on' else 'off' end,
       'agents',case when f.state='connected' then e.agents else '[]'::jsonb end,
       'revision',coalesce(c.revision,f.observed_ms,0),
       'alsoWhenScheduled',p.plan<>'opencode-go' and coalesce(f.state='connected' and e.agents<>'[]'::jsonb and coalesce(c.also_when_scheduled,true),false),
       'scheduledAgents',case when p.plan<>'opencode-go' and f.state='connected' and coalesce(c.also_when_scheduled,true) then e.agents else '[]'::jsonb end
     ) || case when f.state='connected' then jsonb_build_object('grantedAt',f.observed_ms) else '{}'::jsonb end
       order by p.plan)
     from (values ('codex'), ('claude'), ('antigravity'), ('opencode-go')) p(plan)
     cross join (select (p_input->>'deviceServiceId')::uuid id) d
     cross join lateral (select coalesce(jsonb_agg(s.agent_principal order by s.agent_principal),'[]'::jsonb) agents
       from atum_private.work_agent_state s
       where s.device_service_id=d.id and s.announced and not s.excluded
         and s.agent_principal in (select jsonb_array_elements_text(v_page->'entitled')::uuid)
         and atum_private.work_consent_covers(p_owner,d.id,s.agent_principal,p.plan)
         and (p.plan<>'opencode-go' or exists (
           select 1 from atum_private.work_opencode_go_macs(p_owner,s.agent_principal,null) m
           where m.device_service_id=d.id))) e
     left join atum_private.work_subscription_facts f on f.device_service_id=d.id and f.provider=p.plan
     left join atum_private.work_consents c on c.owner=p_owner and c.provider=p.plan
     where p.plan<>'opencode-go' or v_opencode_go));
 end if;
 return v_page||jsonb_build_object('selections',coalesce((select jsonb_agg(jsonb_build_object('agentPrincipal',c.agent,
    'selection',c.work_selection||jsonb_build_object('revision',c.revision)) order by c.agent)
   from atum_private.matrix_model_choices c where c.owner=p_owner and c.work_selection is not null
     and (v_opencode_go or c.work_selection->>'plan'<>'opencode-go')
     and c.agent in (select jsonb_array_elements_text(v_page->'entitled')::uuid)),'[]'::jsonb));
end $$;

-- This internal service RPC feeds Shell, which negotiates the agent-facing response.

create or replace function atum.agent_runtime_work_subscriptions(p_credential text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare binding jsonb; v_owner uuid; v_agent uuid;
begin
  binding:=atum.agent_runtime_credential_check(p_credential);
  if binding->>'desired'<>'running' or binding->>'state'<>'active' then raise exception 'runtime_stale'; end if;
  v_owner:=(binding->>'owner')::uuid; v_agent:=(binding->>'agent')::uuid;
  return jsonb_build_object('owner',v_owner,'agent',v_agent,'subscriptions',coalesce((
    select jsonb_agg(jsonb_build_object('deviceServiceId',d.device_service_id,'provider',p.plan,
        'consented',atum_private.work_consent_covers(v_owner,d.device_service_id,v_agent,p.plan),
        'alsoWhenScheduled',atum_private.work_consent_covers(v_owner,d.device_service_id,v_agent,p.plan) and coalesce(c.also_when_scheduled,true),
        'connected',coalesce(atum_private.work_subscription_status(d.device_service_id,p.plan)='connected',false),
        'consentRevision',coalesce(c.revision,f.observed_ms,0),'appliedRevision',coalesce(c.revision,f.observed_ms,0))
      order by d.created_at,d.device_service_id,p.plan)
    from atum_private.device_services d
      cross join (values ('codex'), ('claude'), ('antigravity'), ('opencode-go')) p(plan)
      left join atum_private.work_consents c on c.owner=v_owner and c.provider=p.plan
      left join atum_private.work_subscription_facts f on f.device_service_id=d.device_service_id and f.provider=p.plan
      join atum_private.work_routes w on w.device_service_id=d.device_service_id and w.enrollment_epoch=d.enrollment_epoch
    where d.owner_principal=v_owner and d.state='active'
      and atum_private.work_agent_eligible(v_owner,v_agent)
      and (p.plan='codex' or atum_private.work_subscription_status(d.device_service_id,p.plan) is not null)),'[]'::jsonb));
end $$;

commit;
