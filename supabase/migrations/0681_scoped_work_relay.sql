-- A base is a delegation to one already enrolled Work Mac. Its human owner
-- keeps the Connect session. The agent can name only its own admitted turn.
begin;
set local lock_timeout = '5s';

alter table atum_private.company_base_mac_grants
  add column work_thread text,
  add column work_run text,
  add constraint scoped_work_target check (
    (work_thread is null and work_run is null) or
    (state = 'redeemed' and work_thread is not null and work_run is not null
      and length(work_thread) between 1 and 256 and length(work_run) between 1 and 256)
  );

-- One projection for status, onboarding, first dispatch and every poll.
create function atum_private.scoped_work_source(
  b atum_private.company_base_macs, p_model text default null
) returns jsonb language sql stable security definer set search_path = '' as $$
  -- The account consent and explicit plan pause are still effective.
  -- A personal per-agent grant alone cannot authorize an organization.
  select pg_catalog.jsonb_build_object(
    'plan',f.plan,
    'server',pg_catalog.jsonb_build_object(
      'deviceServiceId',s.device_service_id,'url',m.connect_url,'expiresAt',s.expires_at_ms,
      'sealedCredential',m.sealed_credential,'keyVersion',m.key_version))
  from atum_private.work_t3_mcp_runtime_candidates(b.custodian_principal) s
  join atum_private.device_service_work_t3_mcp m using(device_service_id)
  join atum_private.work_signed_in_plan_macs(b.custodian_principal) f using(device_service_id)
  join atum_private.work_device_liveness_view(b.custodian_principal) l using(device_service_id)
  join atum_private.work_account_consents ac on ac.owner = b.custodian_principal and ac.state = 'on'
  left join atum_private.work_consents c on c.owner = ac.owner and c.provider = f.plan
  where s.device_service_id = b.device_service_id and m.connect_url = b.endpoint || '/mcp'
    and l.liveness_source = 'heartbeat' and l.liveness = 'online'
    and f.plan in ('codex','claude') and atum_private.work_subscription_status(b.device_service_id,f.plan) = 'connected'
    and (c.state = 'off' and c.revoked_at > ac.granted_at) is not true
    and b.state = 'active' and b.expires_at > pg_catalog.clock_timestamp()
    and not atum_private.company_rollout_is_held(b.company_id, b.custodian_principal)
    and (p_model is null or p_model like f.plan || ':%')
  order by case f.plan when 'codex' then 0 else 1 end limit 1
$$;
revoke all on function atum_private.scoped_work_source(atum_private.company_base_macs,text)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- A channel may use an admin's Mac. The private greeting can only advertise
-- the Mac of the person who will receive that greeting.
create function atum_private.scoped_work_dm_ready(p_company uuid, p_member uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from atum_private.company_base_macs b
    where b.company_id = p_company and b.custodian_principal = p_member
      and b.last_heartbeat_at > pg_catalog.clock_timestamp() - interval '90 seconds'
      and atum_private.scoped_work_source(b) is not null)
$$;
revoke all on function atum_private.scoped_work_dm_ready(uuid,uuid)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- Selecting an already-online Mac need not wait for the next heartbeat.
create function atum_private.work_base_selected() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.state = 'active' then
    select l.last_heartbeat_at into new.last_heartbeat_at
      from atum_private.work_device_liveness l
     where l.device_service_id = new.device_service_id and l.enrollment_epoch = new.enrollment_epoch
       and l.tunnel_state = 'online';
  end if;
  return new;
end $$;
revoke all on function atum_private.work_base_selected()
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
create trigger work_base_selected before insert or update of device_service_id,enrollment_epoch,epoch
  on atum_private.company_base_macs for each row execute function atum_private.work_base_selected();

-- Mirror only the authenticated heartbeat into the existing base status.
-- No new polling loop or client-supplied clock. Clearing/replacing the base
-- and rotating the enrollment continue to use the original revocation logic.
create function atum_private.work_base_liveness() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  update atum_private.company_base_macs b
     set last_heartbeat_at = case when new.tunnel_state = 'online' then new.last_heartbeat_at end
   where b.state = 'active' and b.device_service_id = new.device_service_id
     and b.enrollment_epoch = new.enrollment_epoch
     and not atum_private.company_rollout_is_held(b.company_id, b.custodian_principal)
     and exists (
       select 1 from atum_private.device_service_work_t3_mcp m
       where m.device_service_id = b.device_service_id and m.connect_url = b.endpoint || '/mcp'
     );
  return new;
end $$;
revoke all on function atum_private.work_base_liveness()
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
create trigger work_base_liveness after insert or update on atum_private.work_device_liveness
  for each row execute function atum_private.work_base_liveness();

-- Only Shell may open the sealed publication. No client chooses a Mac,
-- principal, plan, URL, room incarnation, model or Work target. The only
-- writer of the target is the trusted launch receipt handler.
create function atum.scoped_work_route(
  p_credential text, p_room text, p_event text, p_capability_digest text,
  p_grant uuid default null, p_thread text default null, p_run text default null
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  binding jsonb;
  t atum_private.company_turns;
  b atum_private.company_base_macs;
  g atum_private.company_base_mac_grants;
  room_key uuid;
  route jsonb;
  fallback constant jsonb := '{"route":"wallet"}';
begin
  binding := atum.agent_runtime_credential_check(p_credential);
  if (binding->>'audience' in ('company','member') and binding->>'desired' = 'running'
      and binding->>'state' = 'active') is not true then raise exception 'matrix_denied'; end if;
  select * into t from atum_private.company_turns
    where agent = (binding->>'agent')::uuid and company = (binding->>'owner')::uuid
      and computer = (binding->>'computer')::uuid and incarnation = (binding->>'incarnation')::uuid
      and generation = (binding->>'generation')::bigint and room = p_room and event = p_event
      and capability_digest = p_capability_digest and admitted and state = 'open' and disposition = 'pending'
      and expires_at > pg_catalog.clock_timestamp();
  if not found or atum_private.company_turn_authority(t) is not true
     or atum_private.company_turn_room_proved(t) is not true then raise exception 'matrix_denied'; end if;

  select * into g from atum_private.company_base_mac_grants where turn_id = t.id;
  if g.grant_id is distinct from p_grant or ((p_thread is not null or p_run is not null)
      and (p_thread is null or p_run is null or p_grant is null)) then raise exception 'matrix_denied'; end if;
  if p_grant is not null and (g.state <> 'redeemed' or
      (atum.company_base_mac_grant_check(g.grant_id,t.company,g.epoch)->>'active') is distinct from 'true') then
    raise exception 'matrix_denied';
  end if;
  select * into b from atum_private.company_base_macs
    where company_id = t.company and state = 'active' and expires_at > pg_catalog.clock_timestamp()
      and last_heartbeat_at > pg_catalog.clock_timestamp() - interval '90 seconds';
  if not found or atum_private.company_rollout_is_held(t.company,b.custodian_principal)
    or atum_private.company_rollout_is_held(t.company,t.member) then
    if p_grant is not null then raise exception 'matrix_denied'; end if;
    return fallback;
  end if;
  select id into room_key from atum_private.company_agent_rooms where company = t.company
    and agent = t.agent and room_id = t.room and status = 'open';
  if atum_private.company_base_mac_turn_allowed(t.id,t.company,t.agent,room_key,t.generation,b.custodian_principal)
      is not true then
    if p_grant is not null then raise exception 'matrix_denied'; end if;
    return fallback;
  end if;

  if p_grant is not null and (g.epoch <> b.epoch or g.device_service_id <> b.device_service_id
      or g.room_incarnation <> room_key or g.environment_id <> b.environment_id) then
    raise exception 'matrix_denied';
  end if;
  route := atum_private.scoped_work_source(b,g.model);
  if route is null then
    if p_grant is not null then raise exception 'matrix_denied'; end if;
    return fallback;
  end if;

  if p_thread is not null then
    update atum_private.company_base_mac_grants set work_thread = p_thread, work_run = p_run
      where grant_id = p_grant and work_thread is null and work_run is null
        and state = 'redeemed' and cancel_requested_at is null and expires_at > pg_catalog.clock_timestamp()
      returning * into g;
    if not found then raise exception 'matrix_denied'; end if;
  end if;
  return route || pg_catalog.jsonb_build_object(
    'route','work','companyId',t.company,'agentId',t.agent,'turnId',t.id,
    'roomIncarnation',room_key,'processGeneration',t.generation,
    'epoch',b.epoch,'environmentId',b.environment_id,'environmentKeySha256',b.environment_key_sha256,
    'owner',b.custodian_principal,'grantId',g.grant_id,'threadId',g.work_thread,'runId',g.work_run);
end $$;
revoke all on function atum.scoped_work_route(text,text,text,text,uuid,text,text)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.scoped_work_route(text,text,text,text,uuid,text,text) to service_role;
-- An empty wallet must not require a hold for a turn already covered by a
-- linked plan. A zero ceiling is a hard stop in company_turn_model_reserve.
-- Keep the original funded shape and reject every partially funded shape.
do $constraints$
declare admission name;
begin
  select conname into strict admission from pg_catalog.pg_constraint
   where conrelid = 'atum_private.company_turns'::regclass and contype = 'c'
     and pg_catalog.pg_get_constraintdef(oid) like '%admitted%hold IS NOT NULL%funding_reservation IS NOT NULL%';
  execute pg_catalog.format('alter table atum_private.company_turns drop constraint %I', admission);
end $constraints$;
alter table atum_private.company_turns
  drop constraint company_turns_ceiling_check,
  add constraint scoped_turn_funding check (
    case when admitted then
      policy_revision is not null and expires_at is not null and ceiling is not null and (
        (hold is not null and funding_reservation is not null and ceiling between 1 and 9007199254740991)
        or (hold is null and funding_reservation is null and ceiling = 0 and coalesce(charged,0) = 0
          and coalesce(released,0) = 0))
    else hold is null and funding_reservation is null and ceiling is null end
  );

-- Preserve the S1 admission, proof, serialization and all policy checks.
-- Only a new insufficient-funds row from *this call* can be promoted. Replays
-- retain their original disposition even after a Mac connects later.
create function atum.scoped_work_reserve(
  p_credential text, p_room text, p_event text, p_source jsonb, p_request jsonb
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  agent_id uuid;
  replay boolean;
  result jsonb;
  t atum_private.company_turns;
  route jsonb;
begin
  -- Use S1's per-room lock, including when nested inside a savepoint.
  agent_id := (atum.company_host_binding(p_credential)->>'agent')::uuid;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'company-turn-reserve:' || agent_id::text || ':' || p_room, 655));
  select exists (select 1 from atum_private.company_turns
    where agent = agent_id and room = p_room and event = p_event) into replay;
  result := atum.company_turn(p_credential, p_room, p_event, p_source, 'reserve', p_request);
  if replay or result->>'state' is distinct from 'insufficient_funds' then return result; end if;
  begin
    update atum_private.company_turns x
      set admitted = true, reserve_state = 'reserved', state = 'open', disposition = 'pending',
          notice_kind = null, window_expires_at = null, expires_at = x.opened_at + interval '10 minutes',
          ceiling = 0, policy_revision = f.revision
      from atum_private.company_funding_policy f
      where x.capability_digest = p_request->>'capabilityDigest' and x.room = p_room and x.event = p_event
        and x.agent = agent_id
        and x.reserve_state = 'insufficient_funds' and not x.admitted and x.disposition = 'notice'
        and f.company = x.company and f.enabled
      returning x.* into t;
    if not found then return result; end if;
    route := atum.scoped_work_route(p_credential, p_room, p_event, t.capability_digest);
    if route->>'route' is distinct from 'work' then raise sqlstate 'P0681'; end if;
  exception when sqlstate 'P0681' then
    -- Roll back the promotion only. The original notice remains replayable.
    return result;
  end;
  return pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object('state','reserved','thread',t.thread));
end $$;
revoke all on function atum.scoped_work_reserve(text,text,text,jsonb,jsonb)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.scoped_work_reserve(text,text,text,jsonb,jsonb) to service_role;

-- Reuse the existing binding, settlement and readiness functions. Each edit
-- needs exactly one matching predecessor, including during rollback.
do $patch$
declare
  row record;
  definition text;
begin
  for row in select * from (values
    ('atum_private.company_s2_binding(uuid,boolean)',
      $before$select * into e from atum_private.cloud_enrollments where owner=r.owner and agent=r.agent$before$,
      $after$-- Membership removal takes the membership before it retires the pair and enrollment.
  -- Take that lock first on the member path, including reads through the host snapshot.
  -- The binding below still checks the pair, actual member, role and admission epoch.
  if c.kind='member' then
    perform 1 from atum_private.company_memberships
      where company=c.company and member=c.member and state='active' for share;
    if not found then raise exception 'matrix_denied'; end if;
  end if;
  select * into e from atum_private.cloud_enrollments where owner=r.owner and agent=r.agent$after$),
    ('atum_private.company_turn_finish(uuid)',
      $before$v_result := ledger.settle_usage(r.hold, v_total, v_key);$before$,
      $after$if r.ceiling = 0 and r.hold is null and v_total = 0 then
    v_result := jsonb_build_object('charged',0,'released',0);
  else
    v_result := ledger.settle_usage(r.hold, v_total, v_key);
  end if;$after$),
    ('atum_private.company_base_mac_status_json(uuid,atum_private.company_base_macs,integer)',
      $before$v_ready := (p_row.state = 'active' and not v_expired and v_heartbeat_fresh);$before$,
      $after$v_ready := (p_row.state = 'active' and not v_expired and v_heartbeat_fresh
    and atum_private.scoped_work_source(p_row) is not null);$after$),
    ('atum.company_owner_dm_onboarding_claim(text,integer,integer,uuid,uuid)',
      $before$execute 'select exists (select 1 from atum_private.company_base_macs where company_id = $1 and state = ''active'' and expires_at > pg_catalog.clock_timestamp())'
        into v_base_mac_ready using i.company_id;$before$,
      $after$v_base_mac_ready := atum_private.scoped_work_dm_ready(i.company_id, i.target_owner_principal);$after$),
    ('atum.company_owner_dm_onboarding_status(uuid,uuid)',
      $before$execute 'select exists (select 1 from atum_private.company_base_macs where company_id = $1 and state = ''active'' and expires_at > pg_catalog.clock_timestamp())'
      into v_base_mac_ready using p_company;$before$,
      $after$v_base_mac_ready := atum_private.scoped_work_dm_ready(p_company, p_actor);$after$)
  ) as edits(signature,original,replacement)
  loop
    definition := pg_catalog.pg_get_functiondef(row.signature::regprocedure);
    if pg_catalog.array_length(pg_catalog.string_to_array(definition,row.original),1) <> 2 then
      raise exception 'unexpected definition: %', row.signature;
    end if;
    execute pg_catalog.replace(definition,row.original,row.replacement);
  end loop;
end $patch$;
commit;
