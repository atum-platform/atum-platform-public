-- Self-work slice A, lane P: the platform half of Work enrollment (contract spec/work-route/v1,
-- atum.work-route/1; plan 2026-11-21-self-work §6, §11.2, §16.8). Decision D20 (owner, 2026-11-21):
-- one Atum service token at the Cloudflare edge, one shared Work Access application; the Mac's grant
-- tells assistants apart. This file records the enrollment FACTS only: the optional `work` block of a
-- device service (work.enrollment.facts). It adds no Cloudflare call, no credential, no token and no
-- grant (0524 holds the grant carry and the revocation sync).
--
-- Server-owned versus Mac-reported (client-trust invariant): the hostname is DERIVED from the device's
-- prepared Mac route (0513) and never accepted from a client; the Access team domain, the Client ID(s) of
-- the shared edge token and the session duration are operator settings; the Work application's audience tag
-- is written by the (separate) provisioner with the service role. The Mac reports only its socket path, its
-- route epoch and the Work screen's acceptance (D9). The shared token's SECRET is never stored here: it
-- reaches cloud computers through the existing host credential custody (docs/operations/work-route.md).
-- Rollback: supabase/rollbacks/0523_work_route_enrollment.down.sql.
begin;
-- Finite wait on the locks the foreign key to device_services takes: a stuck holder fails the migration, never the table.
set local lock_timeout='5s';

create function atum_private.work_client_ids_valid(p_ids text[]) returns boolean language sql immutable
set search_path=pg_catalog,pg_temp as $$
  select p_ids is not null and cardinality(p_ids)<=2 and not exists(select 1 from unnest(p_ids) c where c is null or c !~ '^[A-Za-z0-9]{16,64}[.]access$')
    and (select count(distinct c) from unnest(p_ids) c)=cardinality(p_ids)
$$;
create table atum_private.work_route_settings (
  singleton boolean primary key default true check (singleton),
  access_team_domain text check (access_team_domain ~ '^[a-z0-9][a-z0-9.-]{1,120}[.]cloudflareaccess[.]com$'
    and length(access_team_domain) between 20 and 160),
  -- One Client ID, or two while the shared token is being rotated; a third is refused (contract D20).
  access_client_ids text[] not null default '{}' check (atum_private.work_client_ids_valid(access_client_ids)),
  session_duration_seconds integer not null default 3600 check (session_duration_seconds between 60 and 86400)
);
alter table atum_private.work_route_settings enable row level security;
revoke all on atum_private.work_route_settings from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
insert into atum_private.work_route_settings(singleton) values (true);

create table atum_private.work_routes (
  device_service_id uuid primary key references atum_private.device_services(device_service_id) on delete cascade,
  -- Server-owned: set only by the provisioner (service role).
  audience_tag text check (audience_tag ~ '^[0-9a-f]{64}$'),
  -- Reported by the Mac.
  socket_path text check (socket_path ~ '^/[A-Za-z0-9._/-]{1,99}$' and octet_length(socket_path) <= 100),
  route_epoch integer not null default 1 check (route_epoch >= 1),
  route_state text not null default 'closed' check (route_state in ('open','closed')),
  grant_accepted_ms bigint check (grant_accepted_ms >= 0),
  grant_epoch integer check (grant_epoch >= 1),
  check ((grant_accepted_ms is null) = (grant_epoch is null)),
  -- Work authority is bound to the native device enrollment epoch (0180): a key rotation moves that epoch in place, and
  -- every grant, carry and enrollment read here is refused until the Mac enrolls again at the new one (0524 also withdraws
  -- the grants and writes the cutoff the moment the rotation commits).
  enrollment_epoch integer not null check (enrollment_epoch >= 1),
  -- The last applied Mac route event, ordered by (route epoch, the Mac's own claimed time): a delayed or replayed event is
  -- older than it and changes nothing. Persisted on the route, never derived from grant rows.
  event_epoch integer not null default 0 check (event_epoch >= 0),
  event_at bigint not null default 0 check (event_at >= 0),
  -- A platform-made closure (a key rotation) holds the route closed until the Mac has durably applied this sequence.
  reopen_barrier_seq bigint not null default 0 check (reopen_barrier_seq >= 0),
  -- The account sync (0524): the head of this Mac's change log and what the Mac has acknowledged.
  head_seq bigint not null default 0 check (head_seq >= 0),
  applied_seq bigint not null default 0 check (applied_seq >= 0),
  settled_seq bigint not null default 0 check (settled_seq >= 0),
  acked_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  check (settled_seq <= applied_seq and applied_seq <= head_seq)
);
alter table atum_private.work_routes enable row level security;
revoke all on atum_private.work_routes from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- The Work hostname sits beside the Mac's own on the same tunnel (plan 11.2): "work-" plus the route's random
-- label under the configured suffix. It exists only once the Mac route is prepared; no client chooses it.
create function atum_private.work_route_host(p_device uuid) returns text language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
  select 'work-'||r.label||s.host_suffix
  from atum_private.mac_routes r cross join atum_private.mac_route_settings s
  where r.device=p_device and r.state='prepared' and s.singleton
$$;

-- work.enrollment.facts, or null while any fact is still missing (the `work` block is optional, so an older
-- Mac, an unprovisioned route and a Mac that has not reported all read the same: no block).
create function atum_private.work_facts(p_device uuid) returns jsonb language plpgsql stable security definer
set search_path=pg_catalog,pg_temp as $$
declare w atum_private.work_routes; s atum_private.work_route_settings; d atum_private.device_services; v_host text;
begin
  select * into d from atum_private.device_services where device_service_id=p_device and state='active';
  if not found then return null; end if;
  select * into w from atum_private.work_routes where device_service_id=p_device;
  if not found or w.audience_tag is null or w.socket_path is null then return null; end if;
  -- Bound to the native enrollment epoch: after a key rotation the block is withdrawn until the Mac enrolls again.
  if w.enrollment_epoch<>d.enrollment_epoch then return null; end if;
  select * into s from atum_private.work_route_settings where singleton;
  if s.access_team_domain is null or cardinality(s.access_client_ids)=0 then return null; end if;
  v_host:=atum_private.work_route_host(p_device);
  if v_host is null then return null; end if;
  return jsonb_build_object('surface','work','workHostname',v_host,'workUrl','https://'||v_host||'/agent/mcp',
    'accessTeamDomain',s.access_team_domain,'accessAudienceTag',w.audience_tag,'accessClientIds',to_jsonb(s.access_client_ids),
    'sessionDurationSeconds',s.session_duration_seconds,'socketPath',w.socket_path,
    'gateId',jsonb_build_object('deviceServiceId',d.device_service_id,'accountId',d.owner_principal,'routeEpoch',w.route_epoch))
    || case when w.grant_accepted_ms is null then '{}'::jsonb
         else jsonb_build_object('workGrant',jsonb_build_object('acceptedAt',w.grant_accepted_ms,'routeEpoch',w.grant_epoch)) end;
end $$;

-- Operator (service role): the Access settings. The Client ID is not a secret; the token's secret is never here.
create function atum.work_route_configure(p_team_domain text,p_client_ids text[],p_session_seconds integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_team_domain is null or p_team_domain !~ '^[a-z0-9][a-z0-9.-]{1,120}[.]cloudflareaccess[.]com$' or length(p_team_domain) not between 20 and 160
    or p_client_ids is null or cardinality(p_client_ids) not between 1 and 2 or exists(select 1 from unnest(p_client_ids) c where c is null or c !~ '^[A-Za-z0-9]{16,64}[.]access$')
    or (select count(distinct c) from unnest(p_client_ids) c)<>cardinality(p_client_ids)
    or p_session_seconds is null or p_session_seconds not between 60 and 86400
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  update atum_private.work_route_settings set access_team_domain=p_team_domain,access_client_ids=p_client_ids,session_duration_seconds=p_session_seconds
    where singleton;
  return jsonb_build_object('accessTeamDomain',p_team_domain,'accessClientIds',to_jsonb(p_client_ids),'sessionDurationSeconds',p_session_seconds);
end $$;

-- Provisioner (service role): the Work application's audience tag for one Mac. A tag is write-once per route:
-- a different tag is a conflict (re-provisioning removes the route first), so a replayed provisioner cannot
-- swap the audience a Mac's gate already checks.
create function atum.work_route_provision(p_device uuid,p_audience_tag text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services; w atum_private.work_routes;
begin
  if p_device is null or p_audience_tag is null or p_audience_tag !~ '^[0-9a-f]{64}$' then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||(select owner_principal::text from atum_private.device_services where device_service_id=p_device),0));
  select * into d from atum_private.device_services where device_service_id=p_device for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if d.state<>'active' then raise exception 'matrix_denied' using detail='revoked'; end if;
  if atum_private.work_route_host(p_device) is null then raise exception 'matrix_denied' using detail='not_prepared'; end if;
  insert into atum_private.work_routes(device_service_id,enrollment_epoch) values (p_device,d.enrollment_epoch) on conflict (device_service_id) do nothing;
  select * into w from atum_private.work_routes where device_service_id=p_device for update;
  if w.audience_tag is not null and w.audience_tag<>p_audience_tag then raise exception 'matrix_conflict' using errcode='PT409',detail='audience_conflict'; end if;
  update atum_private.work_routes set audience_tag=p_audience_tag,updated_at=clock_timestamp() where device_service_id=p_device;
  return jsonb_build_object('deviceServiceId',p_device,'workHostname',atum_private.work_route_host(p_device));
end $$;

-- Owner (the signed-in Mac): the facts the Mac reports (work.enrollment.facts, Mac part). Nothing here is a
-- hostname, a tag, a Client ID or a secret. The route epoch only moves forward (the contract's identity rule).
create function atum.device_service_work_enroll(p_owner uuid,p_input jsonb) returns jsonb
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

-- Owner read: the facts of each of the owner's active Macs, keyed by device (the Shell merges them into the
-- device record as its optional `work` block; the 0180 projection is not replaced).
create function atum.device_service_work_facts_list(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('work',coalesce((select jsonb_object_agg(d.device_service_id::text,f.facts)
    from atum_private.device_services d cross join lateral (select atum_private.work_facts(d.device_service_id) facts) f
    where d.owner_principal=p_owner and d.state='active' and f.facts is not null),'{}'::jsonb));
end $$;

revoke all on function atum_private.work_client_ids_valid(text[]),atum_private.work_route_host(uuid),atum_private.work_facts(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.work_route_configure(text,text[],integer),atum.work_route_provision(uuid,text),
  atum.device_service_work_enroll(uuid,jsonb),atum.device_service_work_facts_list(uuid)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.work_route_configure(text,text[],integer),atum.work_route_provision(uuid,text),
  atum.device_service_work_enroll(uuid,jsonb),atum.device_service_work_facts_list(uuid) to service_role;
commit;
