begin;

-- Invalidate plan facts in the existing native-key rotation transaction.
create or replace function atum_private.work_route_cutoff(p_device uuid) returns void language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
declare a record;
begin
  perform 1 from atum_private.work_routes where device_service_id=p_device for update;
  if not found then return; end if;
  for a in select agent_principal from atum_private.work_agent_state where device_service_id=p_device and announced order by agent_principal loop
    perform atum_private.work_cutoff_agent(p_device,a.agent_principal,'owner');
  end loop;
  delete from atum_private.work_grants where device_service_id=p_device;
  delete from atum_private.work_subscription_facts where device_service_id=p_device;
  update atum_private.work_routes set route_state='closed',reopen_barrier_seq=head_seq,updated_at=clock_timestamp() where device_service_id=p_device;
end $$;

-- Preserve enrollment and retries while covering rotations begun before 0556.
create or replace function atum.device_service_work_enroll(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services; w atum_private.work_routes; v_gate jsonb; v_epoch integer; v_accepted bigint; v_grant_epoch integer;
  v_socket text; v_now_ms bigint:=floor(extract(epoch from clock_timestamp())*1000);
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_enroll'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','deviceServiceId','socketPath','gateId','workGrant'))
    or coalesce(p_input->>'deviceServiceId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'gateId') is distinct from 'object' or coalesce(p_input->>'socketPath','') !~ '^/[A-Za-z0-9._/-]{1,99}$'
    or octet_length(p_input->>'socketPath')>100
    or (p_input ? 'workGrant' and jsonb_typeof(p_input->'workGrant') is distinct from 'object')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_gate:=p_input->'gateId'; v_socket:=p_input->>'socketPath';
  if exists(select 1 from jsonb_object_keys(v_gate) k where k not in ('deviceServiceId','accountId','routeEpoch'))
    or coalesce(v_gate->>'deviceServiceId','') <> p_input->>'deviceServiceId'
    or coalesce(v_gate->>'accountId','') <> p_owner::text
    or jsonb_typeof(v_gate->'routeEpoch') is distinct from 'number' or coalesce(v_gate->>'routeEpoch','') !~ '^[1-9][0-9]{0,8}$'
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_epoch:=(v_gate->>'routeEpoch')::integer;
  if p_input ? 'workGrant' then
    if exists(select 1 from jsonb_object_keys(p_input->'workGrant') k where k not in ('acceptedAt','routeEpoch'))
      or jsonb_typeof(p_input->'workGrant'->'acceptedAt') is distinct from 'number' or coalesce(p_input->'workGrant'->>'acceptedAt','') !~ '^[0-9]{1,15}$'
      or jsonb_typeof(p_input->'workGrant'->'routeEpoch') is distinct from 'number' or coalesce(p_input->'workGrant'->>'routeEpoch','') !~ '^[1-9][0-9]{0,8}$'
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
    v_accepted:=(p_input->'workGrant'->>'acceptedAt')::bigint; v_grant_epoch:=(p_input->'workGrant'->>'routeEpoch')::integer;
    -- A Mac cannot claim a consent from the future (60 s of clock skew, as in the contract) or at an epoch it has not reached.
    if v_accepted>v_now_ms+60000 or v_grant_epoch>v_epoch then raise exception 'matrix_invalid' using detail='invalid'; end if;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into d from atum_private.device_services where device_service_id=(p_input->>'deviceServiceId')::uuid and owner_principal=p_owner for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if d.state<>'active' then raise exception 'matrix_denied' using detail='revoked'; end if;
  insert into atum_private.work_routes(device_service_id,enrollment_epoch) values (d.device_service_id,d.enrollment_epoch) on conflict (device_service_id) do nothing;
  select * into w from atum_private.work_routes where device_service_id=d.device_service_id for update;
  if v_epoch<w.route_epoch then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_epoch'; end if;
  -- A rotation already in flight when 0556 was applied can still have old facts.
  -- Drop them before re-binding the route, under the same device and route locks.
  if w.enrollment_epoch<>d.enrollment_epoch then
    delete from atum_private.work_subscription_facts where device_service_id=d.device_service_id;
  end if;
  -- The acceptance never moves backwards: an older acceptance is ignored, not an error (a retried request).
  -- Enrolling again after a key rotation re-binds the route to the device's current enrollment epoch (0524 closed it and
  -- wrote the cutoff when the rotation committed; it stays closed until the Mac applied that cutoff and reports open).
  update atum_private.work_routes set socket_path=v_socket,route_epoch=v_epoch,enrollment_epoch=d.enrollment_epoch,
    grant_accepted_ms=case when v_accepted is not null and (w.grant_accepted_ms is null or v_grant_epoch>=w.grant_epoch) then v_accepted else w.grant_accepted_ms end,
    grant_epoch=case when v_accepted is not null and (w.grant_epoch is null or v_grant_epoch>=w.grant_epoch) then v_grant_epoch else w.grant_epoch end,
    updated_at=clock_timestamp()
    where device_service_id=d.device_service_id;
  return jsonb_build_object('deviceServiceId',d.device_service_id,'work',atum_private.work_facts(d.device_service_id));
end $$;

-- Share 0548's active-owner and expiry predicate. The helper carries only metadata.
create or replace function atum_private.work_t3_mcp_publications(p_owner uuid)
returns table (device_service_id uuid, expires_at_ms bigint, unexpired boolean)
language sql stable security invoker set search_path = pg_catalog, pg_temp as $$
  select d.device_service_id, m.expires_at_ms,
    m.expires_at_ms > floor(extract(epoch from statement_timestamp()) * 1000)
  from atum_private.device_services d
  join atum_private.device_service_work_t3_mcp m using (device_service_id)
  where d.owner_principal = p_owner and d.state = 'active'
$$;
revoke all on function atum_private.work_t3_mcp_publications(uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

-- Select the same owner-wide candidates for the runtime and the readiness read.
-- Filter and cap the publications before joining to plans or credentials.
create or replace function atum_private.work_t3_mcp_runtime_candidates(p_owner uuid)
returns table (device_service_id uuid, expires_at_ms bigint)
language sql stable security invoker set search_path = pg_catalog, pg_temp as $$
  select p.device_service_id, p.expires_at_ms
  from atum_private.work_t3_mcp_publications(p_owner) p
  where p.unexpired
  order by p.device_service_id
  limit 16
$$;
revoke all on function atum_private.work_t3_mcp_runtime_candidates(uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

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
    ) order by s.device_service_id)
    from atum_private.work_t3_mcp_runtime_candidates((binding->>'owner')::uuid) s
    join atum_private.device_service_work_t3_mcp m using (device_service_id)
  ), '[]'::jsonb));
end $$;

-- Both owner reads count sign-ins from active Macs in their current enrollment.
-- A stale report still counts while the Mac is sleeping. A sign-in recorded before the
-- Mac's last native key rotation never counts: a rotation and re-enrollment completed
-- before 0556 left matching epochs and the old facts in place, and only a report after
-- the rotation (which refreshes recorded_at) proves the sign-in for the new keys.
create or replace function atum_private.work_signed_in_plan_macs(p_owner uuid)
returns table (plan text, device_service_id uuid, models jsonb, recorded_at timestamptz)
language sql stable security invoker set search_path = pg_catalog, pg_temp as $$
  select f.provider, f.device_service_id, f.models, f.recorded_at
  from atum_private.device_services d
  join atum_private.work_subscription_facts f using (device_service_id)
  where d.owner_principal = p_owner and d.state = 'active'
    and (d.rotated_at is null or f.recorded_at > d.rotated_at)
    and atum_private.work_subscription_status(d.device_service_id, f.provider) in ('connected', 'stale')
$$;
revoke all on function atum_private.work_signed_in_plan_macs(uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

-- Preserve 0555's catalogue projection and use of all unexpired publications.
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
             coalesce(publication.unexpired, false) as published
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

-- An owner-wide read for Connections. Only runtime candidates can make a plan
-- ready. An expired publication still distinguishes expiry from a missing grant.
create or replace function atum.device_service_work_plan_readiness_read(p_owner uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  checked_at bigint := floor(extract(epoch from statement_timestamp()) * 1000)::bigint;
begin
  if not exists (select 1 from atum.principals p where p.id = p_owner and p.kind = 'human' and p.state = 'active') then
    raise exception 'matrix_denied';
  end if;

  return (
    with connected_plans as (
      select f.plan, max(candidate.expires_at_ms) as valid_until,
        bool_or(not publication.unexpired) as has_expired_publication
      from atum_private.work_signed_in_plan_macs(p_owner) f
      left join atum_private.work_t3_mcp_runtime_candidates(p_owner) candidate using (device_service_id)
      left join atum_private.work_t3_mcp_publications(p_owner) publication using (device_service_id)
      group by f.plan
    )
    select jsonb_build_object(
      'profile', 'atum.work-plan-readiness/1',
      'checkedAt', checked_at,
      'plans', jsonb_object_agg(p.plan, case
        when c.valid_until is not null then jsonb_build_object('state', 'ready', 'validUntil', c.valid_until)
        when c.has_expired_publication then jsonb_build_object('state', 'grant_expired')
        when c.plan is not null then jsonb_build_object('state', 'grant_missing')
        else jsonb_build_object('state', 'not_connected')
      end)
    )
    from (values ('codex'), ('claude'), ('antigravity')) p(plan)
    left join connected_plans c using (plan)
  );
end $$;

revoke all on function atum.device_service_work_plan_readiness_read(uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.device_service_work_plan_readiness_read(uuid) to service_role;

commit;
