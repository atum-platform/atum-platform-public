-- REQ-MULTIMAC-T3-FAILOVER-01 · Slice P1 · Migration 0675
-- The owner's saved Mac order (atum.work-route/1.9), and proven, revocable Mac peers
-- (atum.work-desktop-peer/1.1). The function contracts are the two pack READMEs of slice P2.
--
-- Standing rule 1 (client-trust invariant): every new table is atum_private with RLS on, no policy and no
-- grant. Owner, revision, enrollment epochs, binding fields and every time come from the registry, the stored
-- host and the server clock. Only the five atum.* functions are callable, by service_role alone.
--
-- The order is a preference, never a grant: it ranks Macs the existing guards already admit. A binding is a
-- record that an assertion was minted, never a credential: it can only be read back or end.
--
-- Lock order everywhere: owner advisory lock, principal, devices by ID, Work routes by ID, then these tables.
-- Rollback: supabase/rollbacks/0675_work_relay_priority.down.sql
begin;
set local lock_timeout = '5s';

-- ── 0. Guards ────────────────────────────────────────────────────────────────────────────────────────────────
do $guard$
declare r record;
begin
  if to_regclass('atum_private.work_relay_priority') is not null
    or to_regclass('atum_private.work_desktop_peer_bindings') is not null then
    raise exception '0675 is already applied';
  end if;
  if to_regprocedure('atum.work_desktop_peer(uuid,jsonb)') is null
    or to_regprocedure('atum.work_mobile_sync_hosts(uuid,uuid)') is null
    or to_regprocedure('atum_private.work_uuid_ok(text)') is null
    or to_regprocedure('atum_private.work_floor_company_host(uuid)') is null
    or to_regprocedure('atum_private.company_rollout_principal_held(uuid)') is null then
    raise exception '0675 requires 0524, 0646, 0657, 0669 and 0672';
  end if;
  for r in select * from (values
    ('atum_private.work_mac_order(uuid)', '1578c7a16168119497bc0d1608651e4b'),
    ('atum_private.work_snapshot_revision(uuid,uuid[])', 'c9cff111869fd82e3a764b27429701bd')
  ) t(signature, body_md5) loop
    if (select md5(p.prosrc) from pg_proc p where p.oid = to_regprocedure(r.signature)) is distinct from r.body_md5 then
      raise exception '0675 predecessor drift: %', r.signature;
    end if;
  end loop;
end $guard$;

-- ── 1. Tables ────────────────────────────────────────────────────────────────────────────────────────────────
create function atum_private.work_relay_priority_order_ok(p_order uuid[]) returns boolean
language sql immutable security definer set search_path = pg_catalog, pg_temp as $$
  select p_order is not null and cardinality(p_order) <= 16
    and (cardinality(p_order) = 0 or (array_ndims(p_order) = 1 and array_lower(p_order, 1) = 1))
    and array_position(p_order, null) is null
    and (select count(distinct u) from unnest(p_order) u) = cardinality(p_order)
$$;

-- No row: the owner never saved an order. An empty order keeps its row and its revision.
create table atum_private.work_relay_priority (
  owner_principal uuid primary key references atum.principals(id) on delete cascade,
  device_order uuid[] not null check (atum_private.work_relay_priority_order_ok(device_order)),
  revision bigint not null check (revision between 1 and 9007199254740991),
  updated_at timestamptz not null default clock_timestamp()
);

-- One-use possession proofs. A row outlives its proof, so a replay is refused for as long as it could verify.
create table atum_private.work_desktop_peer_nonces (
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete cascade,
  nonce text not null check (nonce ~ '^[A-Za-z0-9_-]{22,128}$'),
  expires_at timestamptz not null,
  primary key (device_service_id, nonce)
);

-- What each minted assertion said. The target asks about it before every action. A row that is gone is revoked.
create table atum_private.work_desktop_peer_bindings (
  assertion_id uuid primary key,
  owner_principal uuid not null references atum.principals(id) on delete cascade,
  caller_kind text not null check (caller_kind in ('desktop', 'mobile')),
  -- A Mac's device service ID, or the random ID of one phone assertion. Never look a phone up as a Mac.
  caller_id uuid not null,
  caller_epoch integer not null check (caller_epoch >= 0),
  target_id uuid not null references atum_private.device_services(device_service_id) on delete cascade,
  target_enrollment_epoch integer not null check (target_enrollment_epoch >= 1),
  route_epoch integer not null check (route_epoch between 1 and 999999999),
  environment_id uuid not null,
  -- The account session a phone minted with. It is a reference, never a secret, and never leaves the platform.
  mobile_session jsonb,
  created_at timestamptz not null default clock_timestamp(),
  -- The longest a peer session can live on the target.
  expires_at timestamptz not null default clock_timestamp() + interval '30 days',
  check (caller_id <> target_id),
  check ((caller_kind = 'mobile') = (caller_epoch = 0)),
  check ((caller_kind = 'mobile') = (mobile_session is not null))
);
create index work_desktop_peer_bindings_owner on atum_private.work_desktop_peer_bindings(owner_principal, expires_at);
create index work_desktop_peer_bindings_target on atum_private.work_desktop_peer_bindings(target_id);
create index work_desktop_peer_bindings_caller on atum_private.work_desktop_peer_bindings(caller_id)
  where caller_kind = 'desktop';

alter table atum_private.work_relay_priority enable row level security;
alter table atum_private.work_desktop_peer_nonces enable row level security;
alter table atum_private.work_desktop_peer_bindings enable row level security;
revoke all on atum_private.work_relay_priority, atum_private.work_desktop_peer_nonces, atum_private.work_desktop_peer_bindings
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

-- Take back the orders a rollback set aside (see the down migration). A Mac that left, moved or enrolled again
-- in the meantime is pruned now, as its trigger would have done.
do $kept$
begin
  if to_regclass('atum_private.work_relay_priority_kept') is null then return; end if;
  insert into atum_private.work_relay_priority(owner_principal, device_order, revision, updated_at)
  select k.owner_principal, o.device_order,
    case when o.device_order = k.device_order then k.revision else least(k.revision + 1, 9007199254740991) end,
    case when o.device_order = k.device_order then k.updated_at else clock_timestamp() end
  from atum_private.work_relay_priority_kept k
  join atum.principals p on p.id = k.owner_principal and p.kind = 'human' and p.state in ('active', 'suspended')
  cross join lateral (
    select coalesce(array_agg(u.id order by u.ord), '{}'::uuid[]) as device_order
    from unnest(k.device_order) with ordinality u(id, ord)
    join atum_private.device_services d on d.device_service_id = u.id and d.owner_principal = k.owner_principal
      and d.state = 'active' and coalesce(d.rotated_at, '-infinity') <= k.updated_at
    join atum_private.work_routes w on w.device_service_id = d.device_service_id and w.enrollment_epoch = d.enrollment_epoch
  ) o;
  drop table atum_private.work_relay_priority_kept;
end $kept$;

-- ── 2. Order the relay and move the snapshot revision ────────────────────────────────────────────────────────
-- One marker each, asserted to occur once. The down migration applies the same edits backwards.
do $edit$
declare r record; v_ddl text;
begin
  for r in select * from (values
    (1, 'atum_private.work_mac_order(uuid)',
      E'    order by r.liveness_rank, r.tier,',
      E'    order by (r.liveness_rank = 3), array_position(pref.device_order, r.device_service_id) nulls last,\n      r.liveness_rank, r.tier,'),
    (2, 'atum_private.work_mac_order(uuid)',
      E'  ) r;\n',
      E'  ) r\n  left join atum_private.work_relay_priority pref on pref.owner_principal = p_owner;\n'),
    (3, 'atum_private.work_snapshot_revision(uuid,uuid[])',
      E'    select revision from atum_private.provider_connections where owner = p_owner\n',
      E'    select revision from atum_private.work_relay_priority where owner_principal = p_owner\n    union all\n    select revision from atum_private.provider_connections where owner = p_owner\n')
  ) t(ord, signature, marker, edit) order by ord loop
    v_ddl := pg_get_functiondef(to_regprocedure(r.signature));
    if length(v_ddl) - length(replace(v_ddl, r.marker, '')) <> length(r.marker) then
      raise exception '0675 marker % not found once in %', r.ord, r.signature;
    end if;
    execute replace(v_ddl, r.marker, r.edit);
  end loop;
end $edit$;

-- ── 3. Lifecycle ─────────────────────────────────────────────────────────────────────────────────────────────
-- Whatever ends a Mac's authority ends its rank, its spent proofs and its peers in the same transaction.
--   device_services: revoked, deleted, new enrollment epoch or new owner. Ends it as caller and as target.
--   work_routes: deleted, or a new route or enrollment epoch. Work was switched off or signed out on that Mac.
--   work_desktop_peer_hosts: withdrawn, or another route epoch or environment. Renewing the same host keeps peers.
--   work_phone_company_hosts: the Mac became a company host. Its rank stays, so the owner can see and remove it.
create function atum_private.work_multimac_authority_ended() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_device uuid; v_owner uuid;
begin
  if tg_op = 'INSERT' then v_device := new.device_service_id; else v_device := old.device_service_id; end if;
  delete from atum_private.work_desktop_peer_bindings
    where target_id = v_device
      or (tg_table_name in ('device_services', 'work_phone_company_hosts') and caller_kind = 'desktop' and caller_id = v_device);
  if tg_table_name = 'device_services' then
    v_owner := old.owner_principal;
    delete from atum_private.work_desktop_peer_nonces where device_service_id = v_device;
  elsif tg_table_name = 'work_routes' then
    select owner_principal into v_owner from atum_private.device_services where device_service_id = v_device;
  end if;
  update atum_private.work_relay_priority
    set device_order = array_remove(device_order, v_device), revision = least(revision + 1, 9007199254740991),
        updated_at = clock_timestamp()
    where owner_principal = v_owner and v_device = any(device_order);
  return null;
end $$;

create trigger work_multimac_device_changed
  after update of state, enrollment_epoch, owner_principal on atum_private.device_services
  for each row when (old.state is distinct from new.state or old.enrollment_epoch is distinct from new.enrollment_epoch
    or old.owner_principal is distinct from new.owner_principal)
  execute function atum_private.work_multimac_authority_ended();
create trigger work_multimac_device_deleted after delete on atum_private.device_services
  for each row execute function atum_private.work_multimac_authority_ended();
create trigger work_multimac_route_changed after update of route_epoch, enrollment_epoch on atum_private.work_routes
  for each row when (old.route_epoch is distinct from new.route_epoch or old.enrollment_epoch is distinct from new.enrollment_epoch)
  execute function atum_private.work_multimac_authority_ended();
create trigger work_multimac_route_deleted after delete on atum_private.work_routes
  for each row execute function atum_private.work_multimac_authority_ended();
create trigger work_multimac_host_changed
  after update of owner_principal, enrollment_epoch, route_epoch, environment_id on atum_private.work_desktop_peer_hosts
  for each row when (old.owner_principal is distinct from new.owner_principal or old.enrollment_epoch is distinct from new.enrollment_epoch
    or old.route_epoch is distinct from new.route_epoch or old.environment_id is distinct from new.environment_id)
  execute function atum_private.work_multimac_authority_ended();
create trigger work_multimac_host_deleted after delete on atum_private.work_desktop_peer_hosts
  for each row execute function atum_private.work_multimac_authority_ended();
create trigger work_multimac_company_host after insert on atum_private.work_phone_company_hosts
  for each row execute function atum_private.work_multimac_authority_ended();

-- Account deletion keeps the principal and device rows as anchors, so nothing here can wait for a cascade.
create function atum_private.work_multimac_owner_deleted() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  delete from atum_private.work_relay_priority where owner_principal = new.id;
  delete from atum_private.work_desktop_peer_bindings where owner_principal = new.id;
  return null;
end $$;
create trigger work_multimac_owner_deleted after update of state on atum.principals
  for each row when (new.state in ('deleting', 'deleted') and old.state is distinct from new.state)
  execute function atum_private.work_multimac_owner_deleted();

-- ── 4. The saved order ───────────────────────────────────────────────────────────────────────────────────────
-- Either record of a company host counts: 0641's table, or 0646's designation and unresolved custody.
create function atum_private.work_multimac_company_host(p_device uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select exists (select 1 from atum_private.work_phone_company_hosts where device_service_id = p_device)
    or atum_private.work_floor_company_host(p_device)
$$;

create function atum.work_relay_priority_read(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found or atum_private.company_rollout_principal_held(p_owner) then raise exception 'matrix_denied'; end if;
  return coalesce(
    (select jsonb_build_object('revision', revision, 'deviceOrder', to_jsonb(device_order))
      from atum_private.work_relay_priority where owner_principal = p_owner),
    '{"revision": 0, "deviceOrder": []}'::jsonb);
end $$;

create function atum.work_relay_priority_set(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_expected bigint;
  v_order uuid[];
  v_eligible boolean;
  v_revision bigint;
  v_stored uuid[];
begin
  if p_input is null or jsonb_typeof(p_input) <> 'object' then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  if p_input - array['expectedRevision', 'deviceOrder'] <> '{}'::jsonb
    or jsonb_typeof(p_input->'expectedRevision') is distinct from 'number'
    or p_input->>'expectedRevision' !~ '^(0|[1-9][0-9]{0,15})$'
    or jsonb_typeof(p_input->'deviceOrder') is distinct from 'array' then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  v_expected := (p_input->>'expectedRevision')::bigint;
  if v_expected > 9007199254740991 or jsonb_array_length(p_input->'deviceOrder') > 16
    or exists (select 1 from jsonb_array_elements(p_input->'deviceOrder') e
      where jsonb_typeof(e.value) <> 'string' or not atum_private.work_uuid_ok(e.value #>> '{}')) then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  select coalesce(array_agg(e.id::uuid order by e.ord), '{}'::uuid[]) into v_order
    from jsonb_array_elements_text(p_input->'deviceOrder') with ordinality e(id, ord);
  if not atum_private.work_relay_priority_order_ok(v_order) then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  -- The advisory lock also serializes two first saves, which have no row to lock.
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found or atum_private.company_rollout_principal_held(p_owner) then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.device_services
    where device_service_id = any(v_order) and owner_principal = p_owner order by device_service_id for share;
  perform 1 from atum_private.work_routes w
    where w.device_service_id = any(v_order)
      and exists (select 1 from atum_private.device_services d
        where d.device_service_id = w.device_service_id and d.owner_principal = p_owner)
    order by w.device_service_id for share of w;
  -- A sleeping Mac may be ranked. A Mac without current Work, a company host, or a Mac that owes a fresh
  -- acceptance under 0646's personal floor may not.
  select count(*) = cardinality(v_order) into v_eligible
    from atum_private.device_services d
    join atum_private.work_routes w on w.device_service_id = d.device_service_id and w.enrollment_epoch = d.enrollment_epoch
    where d.device_service_id = any(v_order) and d.owner_principal = p_owner and d.state = 'active' and d.platform = 'macos'
      and w.socket_path is not null
      and (w.personal_floor_epoch is null or w.grant_epoch >= w.personal_floor_epoch)
      and not atum_private.work_multimac_company_host(d.device_service_id);

  select revision, device_order into v_revision, v_stored
    from atum_private.work_relay_priority where owner_principal = p_owner for update;
  v_revision := coalesce(v_revision, 0);
  v_stored := coalesce(v_stored, '{}'::uuid[]);
  -- Before eligibility: a Mac that was just removed also moved the revision, and the owner should reload, not be denied.
  if v_expected <> v_revision then
    raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'selection_revision';
  end if;
  if not v_eligible then raise exception 'matrix_denied'; end if;
  if v_order <> v_stored then
    insert into atum_private.work_relay_priority as p (owner_principal, device_order, revision)
      values (p_owner, v_order, 1)
      on conflict (owner_principal) do update
        set device_order = excluded.device_order, revision = p.revision + 1, updated_at = clock_timestamp()
      returning p.revision into v_revision;
  end if;
  return jsonb_build_object('revision', v_revision, 'deviceOrder', to_jsonb(v_order));
end $$;

-- ── 5. Proven peers ──────────────────────────────────────────────────────────────────────────────────────────
-- Record what an assertion will say, only when Shell will mint it: the target is online, unrestricted and has a
-- current host. `p_peer` is one row of the directory answer, read under the target's lock.
create function atum_private.work_desktop_peer_bind(
  p_assertion_id uuid, p_owner uuid, p_kind text, p_caller uuid, p_caller_epoch integer, p_peer jsonb, p_session jsonb
) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_target uuid := (p_peer->>'deviceServiceId')::uuid;
begin
  if v_target is null or p_peer->>'livenessState' is distinct from 'online'
    or jsonb_typeof(p_peer->'host') is distinct from 'object'
    or atum_private.work_multimac_company_host(v_target) then
    return;
  end if;
  delete from atum_private.work_desktop_peer_bindings
    where owner_principal = p_owner and expires_at <= clock_timestamp();
  insert into atum_private.work_desktop_peer_bindings(
    assertion_id, owner_principal, caller_kind, caller_id, caller_epoch,
    target_id, target_enrollment_epoch, route_epoch, environment_id, mobile_session
  ) values (
    p_assertion_id, p_owner, p_kind, p_caller, p_caller_epoch,
    v_target, (p_peer->>'enrollmentEpoch')::integer, (p_peer#>>'{host,routeEpoch}')::integer,
    (p_peer#>>'{host,environmentId}')::uuid, p_session
  );
end $$;

create function atum.work_desktop_peer_signed(
  p_owner uuid, p_input jsonb, p_proof jsonb, p_verified_key_id text, p_assertion_id uuid
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  caller atum_private.device_services;
  v_op text := p_input->>'operation';
  v_mint boolean := coalesce(p_input->>'operation' = 'work_desktop_peer_assertion_mint', false);
  v_target uuid;
  v_answer jsonb;
begin
  if v_op is null or v_op not in ('work_desktop_peer_host_set', 'work_desktop_peer_host_clear', 'work_desktop_peer_assertion_mint')
    or not atum_private.work_uuid_ok(p_input->>'deviceServiceId')
    or v_mint <> (p_assertion_id is not null)
    or (v_mint and not atum_private.work_uuid_ok(p_input->>'targetDeviceServiceId')) then
    return '{"error": "invalid"}'::jsonb;
  end if;
  if v_mint then v_target := (p_input->>'targetDeviceServiceId')::uuid; end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found or atum_private.company_rollout_principal_held(p_owner) then return '{"error": "caller_denied"}'::jsonb; end if;
  -- Both sides in ID order. Two Macs minting for each other never wait on one another.
  perform 1 from atum_private.device_services
    where device_service_id in ((p_input->>'deviceServiceId')::uuid, v_target) and owner_principal = p_owner
    order by device_service_id for update;
  select * into caller from atum_private.device_services
    where device_service_id = (p_input->>'deviceServiceId')::uuid and owner_principal = p_owner
      and state = 'active' and platform = 'macos';
  if not found then return '{"error": "caller_denied"}'::jsonb; end if;

  -- Shell verified the signature against the key it read before this lock. Both must still be the Mac's current ones.
  if p_verified_key_id is distinct from caller.identity_key_id
    or p_proof->>'enrollmentEpoch' is distinct from caller.enrollment_epoch::text
    or p_proof->>'owner' is distinct from p_owner::text
    or p_proof->>'deviceServiceId' is distinct from caller.device_service_id::text
    or p_proof->>'operation' is distinct from v_op
    or coalesce(p_proof->>'nonce', '') !~ '^[A-Za-z0-9_-]{22,128}$'
    or (case when p_proof->>'expiresAt' ~ '^[1-9][0-9]{0,10}$'
          then to_timestamp((p_proof->>'expiresAt')::bigint) <= clock_timestamp() else true end) then
    return '{"error": "bad_proof"}'::jsonb;
  end if;
  delete from atum_private.work_desktop_peer_nonces
    where device_service_id = caller.device_service_id and expires_at < clock_timestamp() - interval '10 minutes';
  insert into atum_private.work_desktop_peer_nonces(device_service_id, nonce, expires_at)
    values (caller.device_service_id, p_proof->>'nonce', to_timestamp((p_proof->>'expiresAt')::bigint))
    on conflict (device_service_id, nonce) do nothing;
  if not found then return '{"error": "proof_replayed"}'::jsonb; end if;

  -- A company host may still withdraw its own address. It may not publish one or reach another Mac.
  if v_op <> 'work_desktop_peer_host_clear' and atum_private.work_multimac_company_host(caller.device_service_id) then
    return '{"error": "company_host_restricted"}'::jsonb;
  end if;
  v_answer := atum.work_desktop_peer(p_owner, p_input);
  if not v_mint or v_answer ? 'error' then return v_answer; end if;
  -- The answer lists only the owner's own active Macs, so this never says anything about somebody else's.
  if v_answer #> '{peers,0}' is not null and atum_private.work_multimac_company_host(v_target) then
    return '{"error": "company_host_restricted"}'::jsonb;
  end if;
  perform atum_private.work_desktop_peer_bind(p_assertion_id, p_owner, 'desktop', caller.device_service_id,
    caller.enrollment_epoch, v_answer #> '{peers,0}', null);
  return v_answer;
end $$;

create function atum.work_mobile_sync_mint(
  p_owner uuid, p_target uuid, p_caller uuid, p_assertion_id uuid, p_session jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_answer jsonb;
  c_mas_id constant text := '^[0-7][0-9A-HJKMNP-TV-Z]{25}$';
begin
  if p_target is null or p_caller is null or p_assertion_id is null or p_caller = p_target
    or p_session is null or jsonb_typeof(p_session) <> 'object' then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  if p_session - array['masUser', 'clientId', 'sessionIds'] <> '{}'::jsonb
    or coalesce(p_session->>'masUser', '') !~ c_mas_id or coalesce(p_session->>'clientId', '') !~ c_mas_id
    or jsonb_typeof(p_session->'sessionIds') is distinct from 'array' then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  if jsonb_array_length(p_session->'sessionIds') not between 1 and 100
    or exists (select 1 from jsonb_array_elements(p_session->'sessionIds') e
      where jsonb_typeof(e.value) <> 'string' or e.value #>> '{}' !~ c_mas_id) then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found or atum_private.company_rollout_principal_held(p_owner) then return '{"error": "caller_denied"}'::jsonb; end if;
  perform 1 from atum_private.device_services
    where device_service_id = p_target and owner_principal = p_owner for update;
  v_answer := atum.work_mobile_sync_hosts(p_owner, p_target);
  perform atum_private.work_desktop_peer_bind(p_assertion_id, p_owner, 'mobile', p_caller, 0,
    v_answer #> '{hosts,0}', p_session);
  return v_answer;
end $$;

-- The target's question before each action. One snapshot, no write, and the first reason that applies.
create function atum.work_desktop_peer_check(
  p_owner uuid, p_target uuid, p_binding jsonb, p_verified_key_id text
) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  target atum_private.device_services;
  b atum_private.work_desktop_peer_bindings;
  h atum_private.work_desktop_peer_hosts;
  v_binding jsonb;
begin
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found or atum_private.company_rollout_principal_held(p_owner) then return '{"error": "caller_denied"}'::jsonb; end if;

  select * into target from atum_private.device_services
    where device_service_id = p_target and owner_principal = p_owner and state = 'active' and platform = 'macos'
      and identity_key_id = p_verified_key_id;
  if not found then return '{"error": "bad_proof"}'::jsonb; end if;

  if not atum_private.work_uuid_ok(p_binding->>'assertionId') then return '{"error": "binding_revoked"}'::jsonb; end if;
  select * into b from atum_private.work_desktop_peer_bindings
    where assertion_id = (p_binding->>'assertionId')::uuid and owner_principal = p_owner and target_id = p_target
      and expires_at > clock_timestamp();
  if not found then return '{"error": "binding_revoked"}'::jsonb; end if;
  v_binding := jsonb_build_object('assertionId', b.assertion_id, 'callerKind', b.caller_kind, 'callerId', b.caller_id,
    'callerEpoch', b.caller_epoch, 'targetEnrollmentEpoch', b.target_enrollment_epoch, 'routeEpoch', b.route_epoch,
    'environmentId', b.environment_id);
  if v_binding is distinct from p_binding or b.target_enrollment_epoch <> target.enrollment_epoch
    or (b.caller_kind = 'desktop' and not exists (select 1 from atum_private.device_services d
      where d.device_service_id = b.caller_id and d.owner_principal = p_owner and d.state = 'active'
        and d.platform = 'macos' and d.enrollment_epoch = b.caller_epoch)) then
    return '{"error": "binding_revoked"}'::jsonb;
  end if;

  if atum_private.work_multimac_company_host(p_target)
    or (b.caller_kind = 'desktop' and atum_private.work_multimac_company_host(b.caller_id)) then
    return '{"error": "company_host_restricted"}'::jsonb;
  end if;

  select * into h from atum_private.work_desktop_peer_hosts
    where device_service_id = p_target and owner_principal = p_owner
      and enrollment_epoch = target.enrollment_epoch and expires_at > clock_timestamp();
  if not found then return '{"error": "target_unavailable"}'::jsonb; end if;
  if h.route_epoch <> b.route_epoch or h.environment_id <> b.environment_id then
    return '{"error": "binding_revoked"}'::jsonb;
  end if;
  return jsonb_build_object('ownerPrincipal', p_owner, 'binding', v_binding, 'session', b.mobile_session);
end $$;

-- ── 6. Grants ────────────────────────────────────────────────────────────────────────────────────────────────
revoke all on function
  atum_private.work_relay_priority_order_ok(uuid[]),
  atum_private.work_multimac_authority_ended(),
  atum_private.work_multimac_owner_deleted(),
  atum_private.work_multimac_company_host(uuid),
  atum_private.work_desktop_peer_bind(uuid, uuid, text, uuid, integer, jsonb, jsonb),
  atum.work_relay_priority_read(uuid),
  atum.work_relay_priority_set(uuid, jsonb),
  atum.work_desktop_peer_signed(uuid, jsonb, jsonb, text, uuid),
  atum.work_mobile_sync_mint(uuid, uuid, uuid, uuid, jsonb),
  atum.work_desktop_peer_check(uuid, uuid, jsonb, text)
from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;
grant execute on function
  atum.work_relay_priority_read(uuid),
  atum.work_relay_priority_set(uuid, jsonb),
  atum.work_desktop_peer_signed(uuid, jsonb, jsonb, text, uuid),
  atum.work_mobile_sync_mint(uuid, uuid, uuid, uuid, jsonb),
  atum.work_desktop_peer_check(uuid, uuid, jsonb, text)
to service_role;

notify pgrst, 'reload schema';
commit;
