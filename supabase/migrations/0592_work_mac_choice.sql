-- Mac choice (atum.work-route/1.5, atum.agent-turns/1.7, device-service 1.8; owner 2026-12-03).
-- The owner may name the Mac that serves a Work selection. The platform stores the choice beside the plan and model, validates it
-- against the owner's own active, consented Mac, clears it when that Mac can no longer serve, stores the Mac's keep-awake fact
-- and computes the one Automatic ranking that the agent (the order of its MCP servers) and the clients (the plan's `machines`) share.
-- Numbering: 0589-0591 are left free for the identity-forward lane (0588+), which builds in parallel.
begin;
set local lock_timeout='5s';

-- 1. The stored selection may carry the chosen Mac. Absent means Automatic; JSON null is never stored.
alter table atum_private.matrix_model_choices drop constraint work_selection_shape;
alter table atum_private.matrix_model_choices add constraint work_selection_shape check (
  work_selection is null or coalesce((jsonb_typeof(work_selection)='object'
    and work_selection ?& array['provider','plan','model']
    and work_selection - array['provider','plan','model','effort','deviceServiceId']='{}'::jsonb
    and work_selection->>'provider'='atum-work' and work_selection->>'plan' in ('codex', 'claude', 'antigravity')
    and (not (work_selection ? 'effort') or work_selection->>'effort' in ('low', 'medium', 'high'))
    and (not (work_selection ? 'deviceServiceId') or (jsonb_typeof(work_selection->'deviceServiceId')='string'
      and work_selection->>'deviceServiceId' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'))
    and jsonb_typeof(work_selection->'model')='string' and length(work_selection->>'model') between 1 and 200),false));
create index matrix_model_choices_mac_choice on atum_private.matrix_model_choices(owner) where work_selection ? 'deviceServiceId';

-- 2. The Mac's own keep-awake fact (device-service 1.8 `hello.power.keepAwake`). Absent row means "not reported".
create table atum_private.device_service_power (
  device_service_id uuid primary key references atum_private.device_services(device_service_id) on delete cascade,
  keep_awake boolean not null,
  reported_at timestamptz not null default clock_timestamp()
);
alter table atum_private.device_service_power enable row level security;
revoke all on atum_private.device_service_power from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

create function atum.device_service_power_report(p_owner uuid, p_device_service uuid, p_keep_awake boolean) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_keep_awake is null then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  if atum_private.work_t3_mcp_lock_device(p_owner, p_device_service) <> 'active' then
    raise exception 'matrix_denied' using detail = 'revoked';
  end if;
  insert into atum_private.device_service_power(device_service_id, keep_awake) values (p_device_service, p_keep_awake)
  on conflict (device_service_id) do update set keep_awake = excluded.keep_awake, reported_at = clock_timestamp();
  return jsonb_build_object('deviceServiceId', p_device_service);
end $$;
revoke all on function atum.device_service_power_report(uuid, uuid, boolean)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.device_service_power_report(uuid, uuid, boolean) to service_role;

-- 3. The one Automatic ranking (DESIGN section 2). Ascending key, best first:
--    tier 0: desktop-class Mac (anything not named like a laptop) with keep-awake not reported off;
--    tier 1: desktop-class with keep-awake off, or a laptop with keep-awake on;
--    tier 2: laptop with keep-awake off or not reported.
--    Then most recently heard from, bucketed to whole hours (the later of its keep-awake report and its newest plan report: the
--    platform stores no heartbeat, so a plan or power report is the proxy for "recently online"), then registration order.
--    Liveness is applied at turn time by the agent, never here.
create function atum_private.work_mac_order(p_owner uuid) returns table (device_service_id uuid, ord bigint)
language sql stable security invoker set search_path = pg_catalog, pg_temp as $$
  select r.device_service_id, row_number() over (order by r.tier, r.bucket desc, r.created_at, r.device_service_id)
  from (
    select d.device_service_id, d.created_at,
      case when d.display_name ~* '(macbook|laptop|notebook)'
        then case when coalesce(p.keep_awake, false) then 1 else 2 end
        else case when coalesce(p.keep_awake, true) then 0 else 1 end end as tier,
      floor(extract(epoch from greatest(
        coalesce(p.reported_at, 'epoch'::timestamptz),
        coalesce((select max(f.recorded_at) from atum_private.work_subscription_facts f where f.device_service_id = d.device_service_id), 'epoch'::timestamptz)
      )) / 3600) as bucket
    from atum_private.device_services d
    left join atum_private.device_service_power p on p.device_service_id = d.device_service_id
    where d.owner_principal = p_owner and d.state = 'active'
  ) r
$$;
revoke all on function atum_private.work_mac_order(uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

-- The agent's server list: the same candidates as before, now capped and ordered by the ranking.
create or replace function atum_private.work_t3_mcp_runtime_candidates(p_owner uuid)
returns table (device_service_id uuid, expires_at_ms bigint)
language sql stable security invoker set search_path = pg_catalog, pg_temp as $$
  select p.device_service_id, p.expires_at_ms
  from atum_private.work_t3_mcp_publications(p_owner) p
  join atum_private.work_mac_order(p_owner) o on o.device_service_id = p.device_service_id
  where p.unexpired
  order by o.ord
  limit 16
$$;

create or replace function atum.agent_runtime_t3_mcp_servers(p_credential text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare binding jsonb;
begin
  binding := atum.agent_runtime_credential_check(p_credential);
  if binding->>'audience' is distinct from 'owner' then raise exception 'runtime_ineligible'; end if;
  if binding->>'desired' is distinct from 'running' or binding->>'state' is distinct from 'active' then
    raise exception 'runtime_stale';
  end if;

  return jsonb_build_object('owner', binding->>'owner', 'servers', coalesce((
    select jsonb_agg(jsonb_build_object(
      'deviceServiceId', s.device_service_id, 'url', m.connect_url, 'expiresAt', s.expires_at_ms,
      'sealedCredential', m.sealed_credential, 'keyVersion', m.key_version
    ) order by o.ord)
    from atum_private.work_t3_mcp_runtime_candidates((binding->>'owner')::uuid) s
    join atum_private.device_service_work_t3_mcp m on m.device_service_id = s.device_service_id
    join atum_private.work_mac_order((binding->>'owner')::uuid) o on o.device_service_id = s.device_service_id
  ), '[]'::jsonb));
end $$;

-- 4. The ranked Macs per plan, beside (never inside) the plan eligibility read: the Macs that are signed in to the plan and covered by the
--    owner's consent for this assistant, best first. An asleep Mac stays listed. Shell sends it only to a client that said it
--    understands it (x-atum-work-selection-device); the 0555 eligibility read and its rows are unchanged.
create function atum.device_service_work_plan_machines_read(p_owner uuid, p_agent uuid, p_plans text[]) returns jsonb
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
      group by f.plan
    ) ml on ml.plan = p.plan
  );
end $$;
revoke all on function atum.device_service_work_plan_machines_read(uuid, uuid, text[])
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.device_service_work_plan_machines_read(uuid, uuid, text[]) to service_role;

-- 5. The setter. `deviceServiceId` absent keeps the stored Mac (while it can still serve the plan), JSON null clears it, a UUID names it.
create or replace function atum.device_service_work_selection_set(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_agent uuid; v_expected bigint; v_selection jsonb; v_revision bigint; v_stored jsonb; v_device uuid; v_plan text;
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
   or v_selection->>'provider' is distinct from 'atum-work' or coalesce(v_selection->>'plan','') not in ('codex', 'claude', 'antigravity')
   or (v_selection ? 'effort' and coalesce(v_selection->>'effort','') not in ('low', 'medium', 'high'))
   or jsonb_typeof(v_selection->'model') is distinct from 'string' or length(v_selection->>'model') not between 1 and 200
   or (v_selection ? 'deviceServiceId' and (jsonb_typeof(v_selection->'deviceServiceId') not in ('string','null')
     or (jsonb_typeof(v_selection->'deviceServiceId')='string' and not atum_private.work_uuid_ok(v_selection->>'deviceServiceId'))))
 then raise exception 'matrix_invalid' using detail='invalid'; end if;
 v_plan:=v_selection->>'plan';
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
 select revision, work_selection into v_revision, v_stored from atum_private.matrix_model_choices where owner=p_owner and agent=v_agent for update;
 if coalesce(v_revision,0)<>v_expected then raise exception 'matrix_conflict' using errcode='PT409',detail='selection_revision'; end if;
 -- Resolve the Mac. A named Mac must be the owner's own active Mac that this plan's consent covers for this assistant; it may be
 -- asleep (its plan fact stays "stale"), so no liveness is asked here.
 if v_selection ? 'deviceServiceId' then
  if jsonb_typeof(v_selection->'deviceServiceId')='null' then
   v_selection:=v_selection-'deviceServiceId';
  else
   v_device:=(v_selection->>'deviceServiceId')::uuid;
   if not exists(select 1 from atum_private.device_services d where d.device_service_id=v_device and d.owner_principal=p_owner and d.state='active'
     and atum_private.work_consent_covers(p_owner,v_device,v_agent,v_plan))
   then raise exception 'matrix_invalid' using detail='invalid_field'; end if;
  end if;
 elsif v_stored ? 'deviceServiceId' then
  -- An older client omits the field: the stored Mac stays, unless it can no longer serve the plan the write now names.
  v_device:=(v_stored->>'deviceServiceId')::uuid;
  if exists(select 1 from atum_private.device_services d where d.device_service_id=v_device and d.owner_principal=p_owner and d.state='active'
    and atum_private.work_consent_covers(p_owner,v_device,v_agent,v_plan))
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

-- 6. A choice never points at a Mac that cannot serve: when a Mac is removed, its plan consent is revoked or narrowed, or the assistant
--    is excluded on it, the stored choice becomes Automatic in the same transaction, with a revision bump.
create function atum_private.work_selection_mac_sweep(p_owner uuid) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  update atum_private.matrix_model_choices c
     set work_selection = c.work_selection - 'deviceServiceId', revision = c.revision + 1, updated_at = clock_timestamp()
   where c.owner = p_owner and c.work_selection ? 'deviceServiceId'
     and not exists (
       select 1 from atum_private.device_services d
       where d.device_service_id = (c.work_selection->>'deviceServiceId')::uuid and d.owner_principal = c.owner and d.state = 'active'
         and atum_private.work_consent_covers(c.owner, d.device_service_id, c.agent, c.work_selection->>'plan'));
end $$;
revoke all on function atum_private.work_selection_mac_sweep(uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

create function atum_private.work_selection_mac_sweep_device() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum_private.work_selection_mac_sweep(new.owner_principal);
  return null;
end $$;
revoke all on function atum_private.work_selection_mac_sweep_device()
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;
create trigger work_selection_mac_sweep after update of state on atum_private.device_services
  for each row when (new.state = 'revoked' and old.state is distinct from new.state)
  execute function atum_private.work_selection_mac_sweep_device();

create function atum_private.work_selection_mac_sweep_consent() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum_private.work_selection_mac_sweep(new.owner);
  return null;
end $$;
revoke all on function atum_private.work_selection_mac_sweep_consent()
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;
create trigger work_selection_mac_sweep after insert or update on atum_private.work_consents
  for each row execute function atum_private.work_selection_mac_sweep_consent();

create function atum_private.work_selection_mac_sweep_agent() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_owner uuid;
begin
  select d.owner_principal into v_owner from atum_private.device_services d where d.device_service_id = new.device_service_id;
  if v_owner is not null then perform atum_private.work_selection_mac_sweep(v_owner); end if;
  return null;
end $$;
revoke all on function atum_private.work_selection_mac_sweep_agent()
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;
create trigger work_selection_mac_sweep after update of excluded, announced on atum_private.work_agent_state
  for each row when (new.excluded is distinct from old.excluded or new.announced is distinct from old.announced)
  execute function atum_private.work_selection_mac_sweep_agent();

commit;
