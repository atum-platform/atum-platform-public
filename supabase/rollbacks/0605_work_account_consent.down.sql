-- Rollback 0605: restore 0596/0597 Work consent functions and drop work_account_consents*.
begin;
set local lock_timeout = '5s';

do $erasure$
declare
  body text;
  patch text := E'delete from atum_private.work_consent_events where owner=p;\n'
    || E' delete from atum_private.work_account_consents where owner=p;\n'
    || E' delete from atum_private.work_account_consent_events where owner=p;\n'
    || E' update atum_private.peer_bot_rooms\n'
    || E'  set initiator_state=case when initiator_owner=p then ''revoked'' else initiator_state end,\n'
    || E'      peer_state=case when peer_owner=p then ''revoked'' else peer_state end,\n'
    || E'      initiator_mxid=case when initiator_owner=p then null else initiator_mxid end,\n'
    || E'      peer_mxid=case when peer_owner=p then null else peer_mxid end,\n'
    || E'      initiator_scope=case when initiator_owner=p then null else initiator_scope end,\n'
    || E'      peer_scope=case when peer_owner=p then null else peer_scope end,\n'
    || E'      revoked_at=coalesce(revoked_at,clock_timestamp()),\n'
    || E'      revoked_by=coalesce(revoked_by,p),\n'
    || E'      revision=case when (initiator_owner=p and initiator_state<>''revoked'')\n'
    || E'        or (peer_owner=p and peer_state<>''revoked'') then revision+1 else revision end\n'
    || E'  where initiator_owner=p or peer_owner=p;';
  marker text := 'delete from atum_private.work_consent_events where owner=p;';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if position(patch in body) > 0 then
    execute replace(body, patch, marker);
  end if;
end $erasure$;

alter table atum_private.peer_bot_rooms
  drop constraint if exists peer_bot_rooms_initiator_mxid_active_check,
  drop constraint if exists peer_bot_rooms_peer_mxid_active_check;
do $peer_not_null$
begin
  if not exists (select 1 from atum_private.peer_bot_rooms where initiator_mxid is null) then
    alter table atum_private.peer_bot_rooms alter column initiator_mxid set not null;
  end if;
  if not exists (select 1 from atum_private.peer_bot_rooms where peer_mxid is null) then
    alter table atum_private.peer_bot_rooms alter column peer_mxid set not null;
  end if;
end $peer_not_null$;

drop function if exists atum.device_service_work_account_consent_read(uuid, jsonb);
drop function if exists atum.device_service_work_account_consent_set(uuid, jsonb);
drop function if exists atum.device_service_work_account_consent_revoke(uuid, jsonb);
drop function if exists atum_private.work_account_consent_record(uuid);

create or replace function atum_private.work_consent_record(p_owner uuid, p_provider text) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce((select jsonb_build_object('provider', c.provider, 'state', c.state, 'agents', case when c.all_owner_agents then '"all"'::jsonb else to_jsonb(c.agents) end, 'devices', to_jsonb(c.devices),
      'alsoWhenScheduled', c.also_when_scheduled, 'revision', c.revision)
      || case when c.granted_at is null then '{}'::jsonb else jsonb_build_object('grantedAt', floor(extract(epoch from c.granted_at) * 1000)::bigint) end
      || case when c.revoked_at is null then '{}'::jsonb else jsonb_build_object('revokedAt', floor(extract(epoch from c.revoked_at) * 1000)::bigint) end
    from atum_private.work_consents c where c.owner = p_owner and c.provider = p_provider),
    jsonb_build_object('provider', p_provider, 'state', 'off', 'agents', '[]'::jsonb, 'devices', '[]'::jsonb, 'alsoWhenScheduled', false, 'revision', 0))
$$;

create or replace function atum_private.work_consent_covers(p_owner uuid, p_device uuid, p_agent uuid, p_provider text) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
 select exists(select 1 from atum_private.device_services d
 join atum_private.work_routes w on w.device_service_id = d.device_service_id and w.enrollment_epoch = d.enrollment_epoch
 left join atum_private.work_consents c on c.owner = p_owner and c.provider = p_provider
 left join atum_private.work_agent_state s on s.device_service_id = d.device_service_id and s.agent_principal = p_agent
 where d.device_service_id = p_device and d.owner_principal = p_owner and d.state = 'active'
 and atum_private.work_agent_eligible(p_owner, p_agent)
 and not coalesce(s.excluded, false)
 and case when c.owner is null then p_provider <> 'opencode-go' and coalesce(s.announced, false) and exists(
   select 1 from atum_private.work_subscription_facts f where f.device_service_id = p_device and f.provider = p_provider and f.state = 'connected')
 else c.state = 'on' and p_device = any(c.devices) and
   (c.all_owner_agents or (p_agent = any(c.agents) and coalesce(s.announced, false))) end)
$$;

create or replace function atum_private.work_consent_snapshot(p_owner uuid, p_device uuid) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('provider', 'codex', 'state', coalesce(c.state, 'off'), 'revision', coalesce(c.revision, 0),
      'agents', coalesce((select jsonb_agg(a order by a) from atum_private.work_entitled(p_owner) a where atum_private.work_consent_covers(p_owner, p_device, a)), '[]'::jsonb),
      'alsoWhenScheduled', coalesce(c.also_when_scheduled, false))
    || case when c.granted_at is null then '{}'::jsonb else jsonb_build_object('grantedAt', floor(extract(epoch from c.granted_at) * 1000)::bigint) end
  from (select 1) one left join atum_private.work_consents c on c.owner = p_owner and c.provider = 'codex'
$$;

create or replace function atum.device_service_work_sync_ack_12(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_result jsonb; v_device uuid; v_rev bigint; v_head bigint;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  if p_input ? 'consentRevision' and (jsonb_typeof(p_input->'consentRevision') is distinct from 'number' or coalesce(p_input->>'consentRevision', '') !~ '^[0-9]{1,15}$')
    then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  v_result := atum.device_service_work_sync_ack(p_owner, p_input - 'consentRevision');
  if p_input ? 'consentRevision' then
    v_device := (p_input->>'deviceServiceId')::uuid; v_rev := (p_input->>'consentRevision')::bigint;
    select coalesce(c.revision, 0) into v_head from (select 1) one left join atum_private.work_consents c on c.owner = p_owner and c.provider = 'codex';
    if v_rev > v_head then raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'ahead_of_head'; end if;
    insert into atum_private.work_consent_delivery(device_service_id, applied_revision) values (v_device, v_rev)
      on conflict (device_service_id) do update set applied_revision = greatest(work_consent_delivery.applied_revision, excluded.applied_revision), applied_at = clock_timestamp();
  end if;
  return v_result;
end $$;

create or replace function atum.device_service_work_consent_set(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_provider text := p_input->>'provider'; c atum_private.work_consents; v_agents uuid[]; v_devices uuid[]; v_sched boolean; v_new_agents uuid[]; v_new_devices uuid[]; v_rev bigint;
  v_item jsonb; v_all boolean := coalesce(p_input->'agents' = '"all"'::jsonb, false);
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_consent_set'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation', 'provider', 'agents', 'devices', 'alsoWhenScheduled'))
    or jsonb_typeof(p_input->'provider') is distinct from 'string' or v_provider not in ('codex', 'claude', 'antigravity', 'opencode-go')
    or not (v_all or case when jsonb_typeof(p_input->'agents') = 'array' then jsonb_array_length(p_input->'agents') between 1 and 256 else false end)
    or jsonb_typeof(p_input->'devices') is distinct from 'array' or jsonb_array_length(p_input->'devices') not between 1 and 32
    or jsonb_typeof(p_input->'alsoWhenScheduled') is distinct from 'boolean'
    or (v_provider = 'opencode-go' and p_input->'alsoWhenScheduled' = 'true'::jsonb)
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  for v_item in select value from jsonb_array_elements(case when v_all then '[]'::jsonb else p_input->'agents' end) loop
    if jsonb_typeof(v_item) is distinct from 'string' or not atum_private.work_uuid_ok(v_item #>> '{}') then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  end loop;
  for v_item in select value from jsonb_array_elements(p_input->'devices') loop
    if jsonb_typeof(v_item) is distinct from 'string' or not atum_private.work_uuid_ok(v_item #>> '{}') then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  end loop;
  select array_agg(x::uuid order by x) into v_agents from jsonb_array_elements_text(case when v_all then '[]'::jsonb else p_input->'agents' end) x;
  select array_agg(x::uuid order by x) into v_devices from jsonb_array_elements_text(p_input->'devices') x;
  if cardinality(v_agents) <> (select count(distinct a) from unnest(v_agents) a) or cardinality(v_devices) <> (select count(distinct d) from unnest(v_devices) d)
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  v_agents := coalesce(v_agents, '{}'::uuid[]);
  v_sched := (p_input->>'alsoWhenScheduled')::boolean;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if exists(select 1 from unnest(v_agents) a where not exists(select 1 from atum_private.work_entitled(p_owner) e where e = a))
    then raise exception 'matrix_denied' using detail = 'not_eligible'; end if;
  if exists(select 1 from unnest(v_devices) x where not exists(select 1 from atum_private.device_services d join atum_private.work_routes w on w.device_service_id = d.device_service_id
      where d.device_service_id = x and d.owner_principal = p_owner and d.state = 'active'))
    then raise exception 'matrix_denied' using detail = 'unknown_device'; end if;
  select * into c from atum_private.work_consents where owner = p_owner and provider = v_provider for update;
  if found and c.state = 'on' and c.all_owner_agents = v_all and c.agents = v_agents and c.devices = v_devices and c.also_when_scheduled = v_sched then
    return atum_private.work_consent_record(p_owner, v_provider);
  end if;
  v_rev := coalesce(c.revision, 0) + 1;
  insert into atum_private.work_consents(owner, provider, state, agents, devices, also_when_scheduled, revision, granted_at, revoked_at, all_owner_agents)
    values (p_owner, v_provider, 'on', v_agents, v_devices, v_sched, v_rev, clock_timestamp(), null, v_all)
    on conflict (owner, provider) do update set all_owner_agents = excluded.all_owner_agents, state = 'on', agents = excluded.agents, devices = excluded.devices, also_when_scheduled = excluded.also_when_scheduled,
      revision = excluded.revision, granted_at = excluded.granted_at, revoked_at = null, updated_at = clock_timestamp();
  insert into atum_private.work_consent_events(owner, provider, kind, revision, agents, devices, also_when_scheduled, all_owner_agents) values (p_owner, v_provider, 'grant', v_rev, v_agents, v_devices, v_sched, v_all);
  return atum_private.work_consent_record(p_owner, v_provider);
end $$;

create or replace function atum.device_service_work_consent_revoke(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_provider text := p_input->>'provider'; c atum_private.work_consents; v_rev bigint;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_consent_revoke'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation', 'provider'))
    or jsonb_typeof(p_input->'provider') is distinct from 'string' or v_provider not in ('codex', 'claude', 'antigravity', 'opencode-go')
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.work_consents where owner = p_owner and provider = v_provider for update;
  if found and c.state = 'off' then return atum_private.work_consent_record(p_owner, v_provider); end if;
  v_rev := coalesce(c.revision, 0) + 1;
  if c.owner is null then
    insert into atum_private.work_consents(owner, provider, state, revision, revoked_at)
    values (p_owner, v_provider, 'off', v_rev, clock_timestamp());
  end if;
  update atum_private.work_consents set all_owner_agents = false, state = 'off', agents = '{}', devices = '{}', also_when_scheduled = false, revision = v_rev, revoked_at = clock_timestamp(), updated_at = clock_timestamp()
    where owner = p_owner and provider = v_provider;
  insert into atum_private.work_consent_events(owner, provider, kind, revision) values (p_owner, v_provider, 'revoke', v_rev);
  return atum_private.work_consent_record(p_owner, v_provider);
end $$;

create or replace function atum.device_service_work_sync_pull_13(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_page jsonb; v_opencode_go boolean := p_input->>'contract' = '1.6';
begin
 if p_input->>'contract' is distinct from '1.3' and not coalesce(v_opencode_go, false) then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
 v_page := atum.device_service_work_sync_pull_12(p_owner, jsonb_set(p_input - 'planConsent', '{contract}', '"1.2"'));
 if p_input->'planConsent' = 'true'::jsonb then
   v_page := v_page || jsonb_build_object('planConsents', (
     select jsonb_agg(jsonb_build_object(
       'provider', p.plan,
       'state', case when f.state = 'connected' and e.agents <> '[]'::jsonb then 'on' else 'off' end,
       'agents', case when f.state = 'connected' then e.agents else '[]'::jsonb end,
       'revision', coalesce(c.revision, f.observed_ms, 0),
       'alsoWhenScheduled', p.plan <> 'opencode-go' and coalesce(f.state = 'connected' and e.agents <> '[]'::jsonb and coalesce(c.also_when_scheduled, true), false),
       'scheduledAgents', case when p.plan <> 'opencode-go' and f.state = 'connected' and coalesce(c.also_when_scheduled, true) then e.agents else '[]'::jsonb end
     ) || case when f.state = 'connected' then jsonb_build_object('grantedAt', f.observed_ms) else '{}'::jsonb end
       order by p.plan)
     from (values ('codex'), ('claude'), ('antigravity'), ('opencode-go')) p(plan)
     cross join (select (p_input->>'deviceServiceId')::uuid id) d
     cross join lateral (select coalesce(jsonb_agg(s.agent_principal order by s.agent_principal), '[]'::jsonb) agents
       from atum_private.work_agent_state s
       where s.device_service_id = d.id and s.announced and not s.excluded
         and s.agent_principal in (select jsonb_array_elements_text(v_page->'entitled')::uuid)
         and atum_private.work_consent_covers(p_owner, d.id, s.agent_principal, p.plan)
         and (p.plan <> 'opencode-go' or exists (
           select 1 from atum_private.work_opencode_go_macs(p_owner, s.agent_principal, null) m
           where m.device_service_id = d.id))) e
     left join atum_private.work_subscription_facts f on f.device_service_id = d.id and f.provider = p.plan
     left join atum_private.work_consents c on c.owner = p_owner and c.provider = p.plan
     where p.plan <> 'opencode-go' or v_opencode_go));
 end if;
 return v_page || jsonb_build_object('selections', coalesce((select jsonb_agg(jsonb_build_object('agentPrincipal', c.agent,
    'selection', c.work_selection || jsonb_build_object('revision', c.revision)) order by c.agent)
   from atum_private.matrix_model_choices c where c.owner = p_owner and c.work_selection is not null
     and (v_opencode_go or c.work_selection->>'plan' <> 'opencode-go')
     and c.agent in (select jsonb_array_elements_text(v_page->'entitled')::uuid)), '[]'::jsonb));
end $$;

create or replace function atum.agent_runtime_work_subscriptions(p_credential text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare binding jsonb; v_owner uuid; v_agent uuid;
begin
  binding := atum.agent_runtime_credential_check(p_credential);
  if binding->>'desired' <> 'running' or binding->>'state' <> 'active' then raise exception 'runtime_stale'; end if;
  v_owner := (binding->>'owner')::uuid; v_agent := (binding->>'agent')::uuid;
  return jsonb_build_object('owner', v_owner, 'agent', v_agent, 'subscriptions', coalesce((
    select jsonb_agg(jsonb_build_object('deviceServiceId', d.device_service_id, 'provider', p.plan,
        'consented', atum_private.work_consent_covers(v_owner, d.device_service_id, v_agent, p.plan),
        'alsoWhenScheduled', atum_private.work_consent_covers(v_owner, d.device_service_id, v_agent, p.plan) and coalesce(c.also_when_scheduled, true),
        'connected', coalesce(atum_private.work_subscription_status(d.device_service_id, p.plan) = 'connected', false),
        'consentRevision', coalesce(c.revision, f.observed_ms, 0), 'appliedRevision', coalesce(c.revision, f.observed_ms, 0))
      order by d.created_at, d.device_service_id, p.plan)
    from atum_private.device_services d
      cross join (values ('codex'), ('claude'), ('antigravity'), ('opencode-go')) p(plan)
      left join atum_private.work_consents c on c.owner = v_owner and c.provider = p.plan
      left join atum_private.work_subscription_facts f on f.device_service_id = d.device_service_id and f.provider = p.plan
      join atum_private.work_routes w on w.device_service_id = d.device_service_id and w.enrollment_epoch = d.enrollment_epoch
    where d.owner_principal = v_owner and d.state = 'active'
      and atum_private.work_agent_eligible(v_owner, v_agent)
      and (p.plan = 'codex' or atum_private.work_subscription_status(d.device_service_id, p.plan) is not null)), '[]'::jsonb));
end $$;

create or replace function atum.device_service_work_selection_set(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_agent uuid; v_expected bigint; v_selection jsonb; v_revision bigint; v_stored jsonb; v_device uuid; v_plan text; v_go_devices uuid[];
begin
 if p_input is null or jsonb_typeof(p_input) is distinct from 'object'
   or not (p_input ?& array['operation','agentPrincipal','expectedRevision','selection'])
   or p_input->>'operation' is distinct from 'work_selection_set'
   or p_input - array['operation','agentPrincipal','expectedRevision','selection'] <> '{}'::jsonb
   or jsonb_typeof(p_input->'selection') is distinct from 'object'
   or jsonb_typeof(p_input->'expectedRevision') is distinct from 'number'
   or (p_input->>'expectedRevision') !~ '^[0-9]{1,16}$'
 then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
 v_agent := (p_input->>'agentPrincipal')::uuid; v_expected := (p_input->>'expectedRevision')::bigint;
 if v_expected > 9007199254740991 then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
 v_selection := p_input->'selection';
 if not (v_selection ?& array['provider','plan','model']) or v_selection - array['provider','plan','model','effort','deviceServiceId'] <> '{}'
   or v_selection->>'provider' is distinct from 'atum-work' or coalesce(v_selection->>'plan', '') not in ('codex', 'claude', 'antigravity', 'opencode-go')
   or (v_selection ? 'effort' and coalesce(v_selection->>'effort', '') not in ('none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra', 'ultrathink'))
   or (v_selection->>'plan' = 'opencode-go' and
       (v_selection ? 'effort' or not atum_private.work_opencode_go_model_ok(v_selection->>'model')))
   or jsonb_typeof(v_selection->'model') is distinct from 'string' or length(v_selection->>'model') not between 1 and 200
   or (v_selection ? 'deviceServiceId' and (jsonb_typeof(v_selection->'deviceServiceId') not in ('string', 'null')
     or (jsonb_typeof(v_selection->'deviceServiceId') = 'string' and not atum_private.work_uuid_ok(v_selection->>'deviceServiceId'))))
 then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
 v_plan := v_selection->>'plan';
 perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
 perform atum_private.matrix_model_owned_agent(p_owner, v_agent);
 if v_plan = 'opencode-go' then
   select array_agg(f.device_service_id) into v_go_devices
   from atum_private.work_opencode_go_macs(p_owner, v_agent, v_selection->>'model') f
   join atum_private.work_t3_mcp_runtime_candidates(p_owner) candidate using (device_service_id);
   if v_go_devices is null then raise exception 'matrix_denied' using detail = 'plan_not_connected_or_consented'; end if;
 elsif not exists(select 1 from atum_private.device_services d
   join atum_private.work_subscription_facts f on f.device_service_id = d.device_service_id and f.provider = v_selection->>'plan'
   where d.owner_principal = p_owner
     and atum_private.work_agent_eligible(p_owner, v_agent)
     and atum_private.work_subscription_status(d.device_service_id, f.provider) in ('connected', 'stale')
     and (exists(select 1 from jsonb_array_elements(f.models) m where m->>'id' = v_selection->>'model')
       or (f.provider = 'codex' and f.models = '[]'::jsonb)))
 then raise exception 'matrix_denied' using detail = 'plan_not_connected_or_consented'; end if;
 select revision, work_selection into v_revision, v_stored from atum_private.matrix_model_choices where owner = p_owner and agent = v_agent for update;
 if coalesce(v_revision, 0) <> v_expected then raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'selection_revision'; end if;
 if v_selection ? 'deviceServiceId' then
  if jsonb_typeof(v_selection->'deviceServiceId') = 'null' then
   v_selection := v_selection - 'deviceServiceId';
  else
   v_device := (v_selection->>'deviceServiceId')::uuid;
   if not exists(select 1 from atum_private.device_services d where d.device_service_id = v_device and d.owner_principal = p_owner and d.state = 'active'
     and atum_private.work_consent_covers(p_owner, v_device, v_agent, v_plan)
     and (v_plan <> 'opencode-go' or v_device = any(v_go_devices)))
   then raise exception 'matrix_invalid' using detail = 'invalid_field'; end if;
  end if;
 elsif v_stored ? 'deviceServiceId' then
  v_device := (v_stored->>'deviceServiceId')::uuid;
  if exists(select 1 from atum_private.device_services d where d.device_service_id = v_device and d.owner_principal = p_owner and d.state = 'active'
    and atum_private.work_consent_covers(p_owner, v_device, v_agent, v_plan)
    and (v_plan <> 'opencode-go' or v_device = any(v_go_devices)))
  then v_selection := v_selection || jsonb_build_object('deviceServiceId', v_device); end if;
 end if;
 if v_selection ? 'deviceServiceId' and v_plan <> 'opencode-go' and not exists (
   select 1 from atum_private.work_subscription_facts f
   where f.device_service_id = (v_selection->>'deviceServiceId')::uuid and f.provider = v_plan
     and atum_private.work_subscription_status(f.device_service_id, f.provider) in ('connected', 'stale')
     and (
       exists(select 1 from jsonb_array_elements(f.models) m where m->>'id' = v_selection->>'model'
         and (not (v_selection ? 'effort') or m->'efforts' @> jsonb_build_array(v_selection->'effort')))
       or (v_plan = 'codex' and f.models = '[]'::jsonb and not (v_selection ? 'effort')
         and not exists(
           select 1 from atum_private.work_subscription_facts known
           join atum_private.device_services d using (device_service_id)
           cross join lateral jsonb_array_elements(known.models) m
           where d.owner_principal = p_owner and d.state = 'active' and known.provider = v_plan
             and atum_private.work_subscription_status(known.device_service_id, known.provider) in ('connected', 'stale')
             and m->>'id' = v_selection->>'model'
         ))
     )
 ) then raise exception 'matrix_invalid' using detail = 'invalid_field'; end if;
 if exists(select 1 from atum_private.matrix_model_choices where owner = p_owner and agent = v_agent and work_selection = v_selection) then
  return v_selection || jsonb_build_object('revision', v_revision);
 end if;
 if v_revision is null then
  insert into atum_private.matrix_model_choices(owner, agent, revision, model, effort, policy_digest, work_selection)
   select p_owner, v_agent, 1, c.alias, c.default_effort, p.policy_digest, v_selection
   from atum_private.matrix_model_policy p join atum_private.matrix_model_catalog c on c.alias = 'nguyet-thuc' and c.active
   where p.singleton and p.active;
  if not found then raise exception 'model_policy_unavailable'; end if;
  v_revision := 1;
 else
  update atum_private.matrix_model_choices set revision = revision + 1, work_selection = v_selection, updated_at = clock_timestamp()
    where owner = p_owner and agent = v_agent returning revision into v_revision;
 end if;
 return v_selection || jsonb_build_object('revision', v_revision);
end $$;

-- Preserve every account consent state before dropping work_account_consents:
-- (1) materialize explicit per-plan rows across all four plans for every owner row
--     in work_account_consents (both state='off' and state='on') so rollback preserves
--     foreground-only (also_when_scheduled = false), preserves explicit per-plan pauses,
--     never falls back to 0596's implicit connected-plan grant, and strictly advances
--     revisions across work_consent_record, sync_pull_13, and agent_runtime_work_subscriptions;
-- (2) also materialize explicit state='off', also_when_scheduled=false rows (ON CONFLICT DO NOTHING)
--     for every owner who has a work_subscription_facts row and no work_account_consents row,
--     so unconsented post-0605 owners cannot be implicitly authorized by 0596's fallback while
--     pre-existing legacy work_consents rows remain untouched.
do $materialize$
begin
  if to_regclass('atum_private.work_account_consents') is not null then
    with active_devices as (
      select
        d.owner_principal as owner,
        array_agg(d.device_service_id order by d.device_service_id) as devices
      from (
        select
          d.owner_principal,
          d.device_service_id,
          row_number() over (partition by d.owner_principal order by d.device_service_id) as n
        from atum_private.device_services d
        join atum_private.work_routes w
          on w.device_service_id = d.device_service_id
         and w.enrollment_epoch = d.enrollment_epoch
        where d.state = 'active'
      ) d
      where d.n <= 32
      group by d.owner_principal
    ),
    desired as (
      select
        ac.owner,
        p.plan as provider,
        case when eff.is_on then 'on' else 'off' end as state,
        eff.is_on as all_owner_agents,
        '{}'::uuid[] as agents,
        case when eff.is_on then ad.devices else '{}'::uuid[] end as devices,
        case when eff.is_on then (ac.also_when_scheduled and p.plan <> 'opencode-go') else false end as also_when_scheduled,
        greatest(coalesce(c.revision, 0), ac.revision) + 1 as revision,
        case when eff.is_on then coalesce(ac.granted_at, clock_timestamp()) else c.granted_at end as granted_at,
        case
          when eff.is_on then null
          when eff.is_paused then c.revoked_at
          else coalesce(ac.revoked_at, c.revoked_at, clock_timestamp())
        end as revoked_at,
        clock_timestamp() as updated_at
      from atum_private.work_account_consents ac
      cross join (values ('codex'), ('claude'), ('antigravity'), ('opencode-go')) p(plan)
      left join atum_private.work_consents c
        on c.owner = ac.owner and c.provider = p.plan
      left join active_devices ad
        on ad.owner = ac.owner
      cross join lateral (
        select
          (ac.state = 'on' and coalesce(c.state = 'off' and c.revoked_at > ac.granted_at, false)) as is_paused,
          (ac.state = 'on'
            and not coalesce(c.state = 'off' and c.revoked_at > ac.granted_at, false)
            and ad.devices is not null) as is_on
      ) eff
    ),
    materialized as (
      insert into atum_private.work_consents (
        owner, provider, state, agents, devices, also_when_scheduled,
        revision, granted_at, revoked_at, updated_at, all_owner_agents
      )
      select
        owner, provider, state, agents, devices, also_when_scheduled,
        revision, granted_at, revoked_at, updated_at, all_owner_agents
      from desired
      on conflict (owner, provider) do update set
        state = excluded.state,
        all_owner_agents = excluded.all_owner_agents,
        agents = excluded.agents,
        devices = excluded.devices,
        also_when_scheduled = excluded.also_when_scheduled,
        revision = excluded.revision,
        granted_at = excluded.granted_at,
        revoked_at = excluded.revoked_at,
        updated_at = excluded.updated_at
      returning owner, provider, state, revision, agents, devices, also_when_scheduled, all_owner_agents
    )
    insert into atum_private.work_consent_events (
      owner, provider, kind, revision, agents, devices, also_when_scheduled, all_owner_agents
    )
    select
      owner,
      provider,
      case when state = 'on' then 'grant' else 'revoke' end,
      revision,
      agents,
      devices,
      also_when_scheduled,
      all_owner_agents
    from materialized;

    with unconsented_owners as (
      select distinct d.owner_principal as owner
      from atum_private.device_services d
      join atum_private.work_subscription_facts f
        on f.device_service_id = d.device_service_id
      left join atum_private.work_account_consents ac
        on ac.owner = d.owner_principal
      where ac.owner is null
    ),
    unconsented_materialized as (
      insert into atum_private.work_consents (
        owner, provider, state, agents, devices, also_when_scheduled,
        revision, granted_at, revoked_at, updated_at, all_owner_agents
      )
      select
        uo.owner,
        p.plan,
        'off',
        '{}'::uuid[],
        '{}'::uuid[],
        false,
        1,
        null,
        clock_timestamp(),
        clock_timestamp(),
        false
      from unconsented_owners uo
      cross join (values ('codex'), ('claude'), ('antigravity'), ('opencode-go')) p(plan)
      on conflict (owner, provider) do nothing
      returning owner, provider, revision, agents, devices, also_when_scheduled, all_owner_agents
    )
    insert into atum_private.work_consent_events (
      owner, provider, kind, revision, agents, devices, also_when_scheduled, all_owner_agents
    )
    select
      owner,
      provider,
      'revoke',
      revision,
      agents,
      devices,
      also_when_scheduled,
      all_owner_agents
    from unconsented_materialized;
  end if;
end $materialize$;

drop table if exists atum_private.work_account_consent_events;
drop table if exists atum_private.work_account_consents;

commit;
