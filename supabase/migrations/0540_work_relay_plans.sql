-- Work relay R2. The wire ID for the Claude Code plan is 'claude'.
-- Extends 0539 account plan facts: connecting consents all eligible assistants,
-- including scheduled work. The existing per-Mac assistant switch remains authoritative.
begin;
set local lock_timeout = '5s';


-- 0539 owns the provider constraint, object model catalog and report function.
-- Do not redefine that function: preserve its validation, ordering and disconnect semantics.
alter table atum_private.work_consents drop constraint work_consents_provider_check,
  add constraint work_consents_provider_check check (provider in ('codex', 'claude', 'antigravity'));

alter table atum_private.work_consent_events drop constraint work_consent_events_provider_check,
  add constraint work_consent_events_provider_check check (provider in ('codex', 'claude', 'antigravity'));

alter table atum_private.matrix_model_choices drop constraint work_selection_shape;
alter table atum_private.matrix_model_choices add constraint work_selection_shape check (
  work_selection is null or coalesce((jsonb_typeof(work_selection)='object'
    and work_selection ?& array['provider','plan','model']
    and work_selection - array['provider','plan','model']='{}'::jsonb
    and work_selection->>'provider'='atum-work' and work_selection->>'plan' in ('codex', 'claude', 'antigravity')
    and jsonb_typeof(work_selection->'model')='string' and length(work_selection->>'model') between 1 and 200),false));

create or replace function atum_private.work_consent_record(p_owner uuid,p_provider text) returns jsonb language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
  select coalesce((select jsonb_build_object('provider',c.provider,'state',c.state,'agents',to_jsonb(c.agents),'devices',to_jsonb(c.devices),
      'alsoWhenScheduled',c.also_when_scheduled,'revision',c.revision)
      || case when c.granted_at is null then '{}'::jsonb else jsonb_build_object('grantedAt',floor(extract(epoch from c.granted_at)*1000)::bigint) end
      || case when c.revoked_at is null then '{}'::jsonb else jsonb_build_object('revokedAt',floor(extract(epoch from c.revoked_at)*1000)::bigint) end
    from atum_private.work_consents c where c.owner=p_owner and c.provider=p_provider),
    jsonb_build_object('provider',p_provider,'state','off','agents','[]'::jsonb,'devices','[]'::jsonb,'alsoWhenScheduled',false,'revision',0))
$$;

create or replace function atum_private.work_subscription_status(p_device uuid,p_provider text) returns text language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
  select case when f.state='disconnected' then 'disconnected'
    when f.recorded_at < clock_timestamp() - interval '86400 seconds' then 'stale' else 'connected' end
  from atum_private.work_subscription_facts f
    join atum_private.device_services d on d.device_service_id=f.device_service_id and d.state='active'
    join atum_private.work_routes w on w.device_service_id=f.device_service_id and w.enrollment_epoch=d.enrollment_epoch
  where f.device_service_id=p_device and f.provider=p_provider
$$;

create or replace function atum_private.work_consent_covers(p_owner uuid,p_device uuid,p_agent uuid,p_provider text) returns boolean language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.work_subscription_facts f
      join atum_private.device_services d on d.device_service_id=f.device_service_id and d.owner_principal=p_owner and d.state='active'
      join atum_private.work_routes w on w.device_service_id=d.device_service_id and w.enrollment_epoch=d.enrollment_epoch
      join atum_private.work_agent_state s on s.device_service_id=d.device_service_id and s.agent_principal=p_agent and s.announced and not s.excluded
    where f.device_service_id=p_device and f.provider=p_provider and f.state='connected'
      and atum_private.work_agent_eligible(p_owner,p_agent))
$$;

create or replace function atum.device_service_work_consent_set(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_provider text := p_input->>'provider'; c atum_private.work_consents; v_agents uuid[]; v_devices uuid[]; v_sched boolean; v_new_agents uuid[]; v_new_devices uuid[]; v_rev bigint;
  v_item jsonb;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_consent_set'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','provider','agents','devices','alsoWhenScheduled'))
    or jsonb_typeof(p_input->'provider') is distinct from 'string' or v_provider not in ('codex', 'claude', 'antigravity')
    or jsonb_typeof(p_input->'agents') is distinct from 'array' or jsonb_array_length(p_input->'agents') not between 1 and 256
    or jsonb_typeof(p_input->'devices') is distinct from 'array' or jsonb_array_length(p_input->'devices') not between 1 and 32
    or jsonb_typeof(p_input->'alsoWhenScheduled') is distinct from 'boolean'
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  for v_item in select value from jsonb_array_elements(p_input->'agents') loop
    if jsonb_typeof(v_item) is distinct from 'string' or not atum_private.work_uuid_ok(v_item #>> '{}') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  end loop;
  for v_item in select value from jsonb_array_elements(p_input->'devices') loop
    if jsonb_typeof(v_item) is distinct from 'string' or not atum_private.work_uuid_ok(v_item #>> '{}') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  end loop;
  select array_agg(x::uuid order by x) into v_agents from jsonb_array_elements_text(p_input->'agents') x;
  select array_agg(x::uuid order by x) into v_devices from jsonb_array_elements_text(p_input->'devices') x;
  if cardinality(v_agents)<>(select count(distinct a) from unnest(v_agents) a) or cardinality(v_devices)<>(select count(distinct d) from unnest(v_devices) d)
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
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
  if found and c.state='on' and c.agents=v_agents and c.devices=v_devices and c.also_when_scheduled=v_sched then
    return atum_private.work_consent_record(p_owner,v_provider);
  end if;
  v_rev:=coalesce(c.revision,0)+1;
  insert into atum_private.work_consents(owner,provider,state,agents,devices,also_when_scheduled,revision,granted_at,revoked_at)
    values (p_owner,v_provider,'on',v_agents,v_devices,v_sched,v_rev,clock_timestamp(),null)
    on conflict (owner,provider) do update set state='on',agents=excluded.agents,devices=excluded.devices,also_when_scheduled=excluded.also_when_scheduled,
      revision=excluded.revision,granted_at=excluded.granted_at,revoked_at=null,updated_at=clock_timestamp();
  insert into atum_private.work_consent_events(owner,provider,kind,revision,agents,devices,also_when_scheduled) values (p_owner,v_provider,'grant',v_rev,v_agents,v_devices,v_sched);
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
  if not found or c.state='off' then return atum_private.work_consent_record(p_owner,v_provider); end if;
  v_rev:=c.revision+1;
  update atum_private.work_consents set state='off',agents='{}',devices='{}',also_when_scheduled=false,revision=v_rev,revoked_at=clock_timestamp(),updated_at=clock_timestamp()
    where owner=p_owner and provider=v_provider;
  insert into atum_private.work_consent_events(owner,provider,kind,revision) values (p_owner,v_provider,'revoke',v_rev);
  return atum_private.work_consent_record(p_owner,v_provider);
end $$;

create or replace function atum.device_service_work_subscription_state(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_provider text := coalesce(p_input->>'provider', 'codex');
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_subscription_read'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','provider')) or v_provider not in ('codex', 'claude', 'antigravity') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('issuedAt',floor(extract(epoch from clock_timestamp())*1000)::bigint,'consent',atum_private.work_consent_record(p_owner,v_provider),
    'facts',coalesce((select jsonb_agg(jsonb_build_object('deviceServiceId',d.device_service_id,'provider',v_provider,'status',st.status,'observedAt',f.observed_ms,'displayName',d.display_name)
        || case when p_input ? 'provider' and f.models is not null then jsonb_build_object('models',f.models) else '{}'::jsonb end
        order by d.device_service_id)
      from atum_private.device_services d
        join atum_private.work_subscription_facts f on f.device_service_id=d.device_service_id and f.provider=v_provider
        cross join lateral (select atum_private.work_subscription_status(d.device_service_id,v_provider) status) st
      where d.owner_principal=p_owner and d.state='active' and st.status is not null),'[]'::jsonb));
end $$;

create or replace function atum.device_service_work_selection_set(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_agent uuid; v_expected bigint; v_selection jsonb; v_revision bigint;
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
 if not (v_selection ?& array['provider','plan','model']) or v_selection-array['provider','plan','model'] <> '{}'::jsonb
   or v_selection->>'provider' is distinct from 'atum-work' or coalesce(v_selection->>'plan','') not in ('codex', 'claude', 'antigravity')
   or jsonb_typeof(v_selection->'model') is distinct from 'string' or length(v_selection->>'model') not between 1 and 200
 then raise exception 'matrix_invalid' using detail='invalid'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
 perform atum_private.matrix_model_owned_agent(p_owner,v_agent);
 if not exists(select 1 from atum_private.device_services d
   join atum_private.work_subscription_facts f on f.device_service_id=d.device_service_id and f.provider=v_selection->>'plan'
   where d.owner_principal=p_owner
     and atum_private.work_agent_eligible(p_owner,v_agent)
     and atum_private.work_subscription_status(d.device_service_id,f.provider) in ('connected','stale')
     and (exists(select 1 from jsonb_array_elements(f.models) m where m->>'id'=v_selection->>'model')
       or (f.provider='codex' and f.models='[]'::jsonb)))
 then raise exception 'matrix_denied' using detail='plan_not_connected_or_consented'; end if;
 select revision into v_revision from atum_private.matrix_model_choices where owner=p_owner and agent=v_agent for update;
 if coalesce(v_revision,0)<>v_expected then raise exception 'matrix_conflict' using errcode='PT409',detail='selection_revision'; end if;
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
       'revision',coalesce(f.observed_ms,0),
       'alsoWhenScheduled',coalesce(f.state='connected' and e.agents<>'[]'::jsonb,false),
       'scheduledAgents',case when f.state='connected' then e.agents else '[]'::jsonb end
     ) || case when f.state='connected' then jsonb_build_object('grantedAt',f.observed_ms) else '{}'::jsonb end
       order by p.plan)
     from (values ('codex'), ('claude'), ('antigravity')) p(plan)
     cross join (select (p_input->>'deviceServiceId')::uuid id) d
     cross join lateral (select coalesce(jsonb_agg(s.agent_principal order by s.agent_principal),'[]'::jsonb) agents
       from atum_private.work_agent_state s
       where s.device_service_id=d.id and s.announced and not s.excluded
         and s.agent_principal in (select jsonb_array_elements_text(v_page->'entitled')::uuid)) e
     left join atum_private.work_subscription_facts f on f.device_service_id=d.id and f.provider=p.plan));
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
        'alsoWhenScheduled',atum_private.work_consent_covers(v_owner,d.device_service_id,v_agent,p.plan),
        'connected',coalesce(atum_private.work_subscription_status(d.device_service_id,p.plan)='connected',false),
        'consentRevision',coalesce(f.observed_ms,0),'appliedRevision',coalesce(f.observed_ms,0))
      order by d.created_at,d.device_service_id,p.plan)
    from atum_private.device_services d
      cross join (values ('codex'), ('claude'), ('antigravity')) p(plan)
      left join atum_private.work_subscription_facts f on f.device_service_id=d.device_service_id and f.provider=p.plan
      join atum_private.work_routes w on w.device_service_id=d.device_service_id and w.enrollment_epoch=d.enrollment_epoch
    where d.owner_principal=v_owner and d.state='active'
      and atum_private.work_agent_eligible(v_owner,v_agent)
      and (p.plan='codex' or atum_private.work_subscription_status(d.device_service_id,p.plan) is not null)),'[]'::jsonb));
end $$;

revoke all on function atum_private.work_consent_record(uuid,text),
  atum_private.work_subscription_status(uuid,text), atum_private.work_consent_covers(uuid,uuid,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
commit;
