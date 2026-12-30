-- C5: current/future owner agents, independent of Mac discovery. Named scopes remain valid.
-- Connection-only legacy grants stay automatic until an explicit consent record exists.
-- The existing owner/agent eligibility, enrolled Mac, and per-Mac exclusion remain authoritative.
begin;
set local lock_timeout='5s';
alter table atum_private.work_consents add column all_owner_agents boolean not null default false;
alter table atum_private.work_consent_events add column all_owner_agents boolean not null default false;
alter table atum_private.work_consents drop constraint work_consents_check;
alter table atum_private.work_consents add constraint work_consents_check check (state <> 'on' or
 (granted_at is not null and revoked_at is null and atum_private.work_uuid_set_ok(agents,case when all_owner_agents then 0 else 1 end,case when all_owner_agents then 0 else 256 end)
 and atum_private.work_uuid_set_ok(devices,1,32)));
alter table atum_private.work_consents add constraint work_consents_off_scope check (state <> 'off' or not all_owner_agents);
-- BEGIN LEGACY COVERAGE BACKFILL
-- 0540 ignored standing scopes. Do not make old fixed lists binding on upgrade.
-- Its source merge (05:00:24Z) is a conservative lower bound on apply time:
-- older tombstones were certainly ignored. Preserve any later explicit revoke.
with widened as (
 update atum_private.work_consents c set state='on', all_owner_agents=true,
   agents='{}', devices=scope.devices, also_when_scheduled=true,
   revision=c.revision+1, granted_at=clock_timestamp(), revoked_at=null,
   updated_at=clock_timestamp()
 from (select d.owner_principal owner, array_agg(d.device_service_id order by d.device_service_id) devices
    from (select d.*, row_number() over (partition by owner_principal order by device_service_id) n
      from atum_private.device_services d where d.state='active' and exists
        (select 1 from atum_private.work_routes w where w.device_service_id=d.device_service_id
          and w.enrollment_epoch=d.enrollment_epoch)) d
    where d.n<=32 group by d.owner_principal) scope
 where c.owner=scope.owner and (c.state='on' or (c.state='off' and not exists
   (select 1 from atum_private.work_consent_events e where e.owner=c.owner and e.provider=c.provider
     and e.kind='revoke' and e.at >= timestamptz '2026-11-23 05:00:24+00')))
 returning c.*
)
insert into atum_private.work_consent_events(owner,provider,kind,revision,agents,devices,also_when_scheduled,all_owner_agents)
 select owner,provider,'grant',revision,agents,devices,also_when_scheduled,all_owner_agents from widened;
-- END LEGACY COVERAGE BACKFILL
create or replace function atum_private.work_consent_record(p_owner uuid,p_provider text) returns jsonb language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
  select coalesce((select jsonb_build_object('provider',c.provider,'state',c.state,'agents',case when c.all_owner_agents then '"all"'::jsonb else to_jsonb(c.agents) end,'devices',to_jsonb(c.devices),
      'alsoWhenScheduled',c.also_when_scheduled,'revision',c.revision)
      || case when c.granted_at is null then '{}'::jsonb else jsonb_build_object('grantedAt',floor(extract(epoch from c.granted_at)*1000)::bigint) end
      || case when c.revoked_at is null then '{}'::jsonb else jsonb_build_object('revokedAt',floor(extract(epoch from c.revoked_at)*1000)::bigint) end
    from atum_private.work_consents c where c.owner=p_owner and c.provider=p_provider),
    jsonb_build_object('provider',p_provider,'state','off','agents','[]'::jsonb,'devices','[]'::jsonb,'alsoWhenScheduled',false,'revision',0))
$$;
create or replace function atum_private.work_consent_record(p_owner uuid) returns jsonb language sql stable security definer
set search_path=pg_catalog,pg_temp as $$ select atum_private.work_consent_record(p_owner,'codex') $$;
create or replace function atum.device_service_work_consent_set(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_provider text := p_input->>'provider'; c atum_private.work_consents; v_agents uuid[]; v_devices uuid[]; v_sched boolean; v_new_agents uuid[]; v_new_devices uuid[]; v_rev bigint;
  v_item jsonb; v_all boolean := coalesce(p_input->'agents'='"all"'::jsonb,false);
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_consent_set'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','provider','agents','devices','alsoWhenScheduled'))
    or jsonb_typeof(p_input->'provider') is distinct from 'string' or v_provider not in ('codex', 'claude', 'antigravity')
    or not (v_all or case when jsonb_typeof(p_input->'agents')='array' then jsonb_array_length(p_input->'agents') between 1 and 256 else false end)
    or jsonb_typeof(p_input->'devices') is distinct from 'array' or jsonb_array_length(p_input->'devices') not between 1 and 32
    or jsonb_typeof(p_input->'alsoWhenScheduled') is distinct from 'boolean'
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
    or jsonb_typeof(p_input->'provider') is distinct from 'string' or v_provider not in ('codex', 'claude', 'antigravity')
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
 and case when c.owner is null then coalesce(s.announced,false) and exists(
   select 1 from atum_private.work_subscription_facts f where f.device_service_id=p_device and f.provider=p_provider and f.state='connected')
 else c.state='on' and p_device=any(c.devices) and
   (c.all_owner_agents or (p_agent=any(c.agents) and coalesce(s.announced,false))) end)
$$;
create or replace function atum_private.work_consent_covers(p_owner uuid,p_device uuid,p_agent uuid) returns boolean language sql stable security definer
set search_path=pg_catalog,pg_temp as $$ select atum_private.work_consent_covers(p_owner,p_device,p_agent,'codex') $$;
create or replace function atum_private.work_consent_snapshot(p_owner uuid,p_device uuid) returns jsonb language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('provider','codex','state',coalesce(c.state,'off'),'revision',coalesce(c.revision,0),
      'agents',coalesce((select jsonb_agg(a order by a) from atum_private.work_entitled(p_owner) a where atum_private.work_consent_covers(p_owner,p_device,a)),'[]'::jsonb),
      'alsoWhenScheduled',coalesce(c.also_when_scheduled,false))
    || case when c.granted_at is null then '{}'::jsonb else jsonb_build_object('grantedAt',floor(extract(epoch from c.granted_at)*1000)::bigint) end
  from (select 1) one left join atum_private.work_consents c on c.owner=p_owner and c.provider='codex'
$$;
create or replace function atum.device_service_work_sync_pull_13(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_page jsonb;
begin
 if p_input->>'contract' is distinct from '1.3' then raise exception 'matrix_invalid' using detail='invalid'; end if;
 v_page:=atum.device_service_work_sync_pull_12(p_owner,jsonb_set(p_input-'planConsent','{contract}','"1.2"'));
 if p_input->'planConsent' = 'true'::jsonb then
   v_page:=v_page||jsonb_build_object('planConsents', (
     select jsonb_agg(jsonb_build_object(
       'provider',p.plan,
       'state',case when f.state='connected' and e.agents<>'[]'::jsonb then 'on' else 'off' end,
       'agents',case when f.state='connected' then e.agents else '[]'::jsonb end,
       'revision',coalesce(c.revision,f.observed_ms,0),
       'alsoWhenScheduled',coalesce(f.state='connected' and e.agents<>'[]'::jsonb and coalesce(c.also_when_scheduled,true),false),
       'scheduledAgents',case when f.state='connected' and coalesce(c.also_when_scheduled,true) then e.agents else '[]'::jsonb end
     ) || case when f.state='connected' then jsonb_build_object('grantedAt',f.observed_ms) else '{}'::jsonb end
       order by p.plan)
     from (values ('codex'), ('claude'), ('antigravity')) p(plan)
     cross join (select (p_input->>'deviceServiceId')::uuid id) d
     cross join lateral (select coalesce(jsonb_agg(s.agent_principal order by s.agent_principal),'[]'::jsonb) agents
       from atum_private.work_agent_state s
       where s.device_service_id=d.id and s.announced and not s.excluded
         and s.agent_principal in (select jsonb_array_elements_text(v_page->'entitled')::uuid)
         and atum_private.work_consent_covers(p_owner,d.id,s.agent_principal,p.plan)) e
     left join atum_private.work_subscription_facts f on f.device_service_id=d.id and f.provider=p.plan
     left join atum_private.work_consents c on c.owner=p_owner and c.provider=p.plan));
 end if;
 return v_page||jsonb_build_object('selections',coalesce((select jsonb_agg(jsonb_build_object('agentPrincipal',c.agent,
    'selection',c.work_selection||jsonb_build_object('revision',c.revision)) order by c.agent)
   from atum_private.matrix_model_choices c where c.owner=p_owner and c.work_selection is not null
     and c.agent in (select jsonb_array_elements_text(v_page->'entitled')::uuid)),'[]'::jsonb));
end $$;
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
      cross join (values ('codex'), ('claude'), ('antigravity')) p(plan)
      left join atum_private.work_consents c on c.owner=v_owner and c.provider=p.plan
      left join atum_private.work_subscription_facts f on f.device_service_id=d.device_service_id and f.provider=p.plan
      join atum_private.work_routes w on w.device_service_id=d.device_service_id and w.enrollment_epoch=d.enrollment_epoch
    where d.owner_principal=v_owner and d.state='active'
      and atum_private.work_agent_eligible(v_owner,v_agent)
      and (p.plan='codex' or atum_private.work_subscription_status(d.device_service_id,p.plan) is not null)),'[]'::jsonb));
end $$;
commit;
