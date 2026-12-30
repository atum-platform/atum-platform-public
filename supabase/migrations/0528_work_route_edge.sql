-- Self-work slice A, Cloudflare lane: the Work edge provisioner's journal-free, lease-fenced reads (plan 2026-11-21-self-work §11.2;
-- decision D20: one Atum service token, one shared Work Access application on `work-*<suffix>`, the Mac's grant tells assistants apart).
-- The provisioner is the existing Mac route provisioner (apps/shell/src/lib/mac-cloudflare.ts). It needs three things 0513/0523 do not give a
-- service caller: (1) which prepared Macs qualify for a Work edge route, (2) a claim on one Mac's route that excludes a concurrent
-- prepare/cleanup while it edits the tunnel's remote configuration, and (3) a way to renew or release that claim. All three reuse the
-- Mac route's own fence and lease (atum_private.mac_routes), so Work edge writes and SSH route writes are serialized by the same
-- mechanism: mac_route_begin answers `mac_route_busy` and mac_route_cleanup_claim answers null while a claim is live.
-- No Cloudflare object id is journaled here: the Work DNS record is found again by its exact name and comment (and the orphan
-- sweep finds it by comment), and its ingress rule lives in the tunnel's remote configuration, which is deleted with the tunnel.
-- Nothing here stores a token, a secret or a client-chosen value. Additive: one column on work_routes, one trigger, new functions;
-- no existing function is replaced.
-- Fix round 1 (cross-family review), two durable additions:
--  (a) the gate's socket path is validated against the exact shape the desktop makes (`<home>/.atum/w/<12 hex>/g`, see work_socket_valid)
--      at the moment a Mac reports it (a trigger on work_routes, so a bad path never reaches the table) and again in `qualifies` (so a
--      loosely shaped path stored before this migration can never be written into a tunnel);
--  (b) `edge_state` records, BEFORE any Cloudflare write, that this Mac's Work resources may exist. The scan lists every Mac whose edge
--      state is 'dirty', so a half-made edge (ingress and DNS written, tag failed, key rotated meanwhile) is still reached and withdrawn.
-- Rollback: supabase/rollbacks/0528_work_route_edge.down.sql.
begin;
set local lock_timeout='5s';

-- The one socket path the Mac's Work gate binds: apps/desktop/electron/work/mount/gate-factory.ts `workSocketPath` =
-- join(<macOS home>/.atum/w, first 12 hex of sha256(account key), 'g'). The home is a macOS user home, so the whole path is anchored:
-- `/Users/<short name>/.atum/w/<12 lowercase hex>/g`, at most 100 bytes, no `..`, no `//`. `/Users/Shared` is the world-writable shared
-- folder, not a user home, and is refused in any letter case (the macOS volume is case-insensitive: `/Users/shared` is the same directory). Anything else (`/var/run/docker.sock`, another prefix, a symlink-looking trick) is not a gate.
create function atum_private.work_socket_valid(p_path text) returns boolean language sql immutable parallel safe
set search_path=pg_catalog,pg_temp as $$
  select p_path is not null and octet_length(p_path)<=100
    and p_path ~ '^/Users/[A-Za-z0-9_][A-Za-z0-9._-]{0,30}/[.]atum/w/[0-9a-f]{12}/g$'
    and p_path !~ '[.][.]' and lower(split_part(p_path,'/',3))<>'shared'
$$;

-- Edge state: 'dirty' from just before the provisioner's first Cloudflare write for this Mac until it has confirmed the Work DNS record
-- and ingress rule are both gone. Never a secret and never a Cloudflare id; it only keeps the Mac in the scan.
alter table atum_private.work_routes add column edge_state text not null default 'none' check (edge_state in ('none','dirty'));

-- A reported path that is not the gate's shape is refused where it is written (0523's work_enroll and any other writer), with the same
-- error as any other invalid enrollment. NULL (a Mac that has not reported) stays allowed.
create function atum_private.work_socket_guard() returns trigger language plpgsql
set search_path=pg_catalog,pg_temp as $$
begin
  if new.socket_path is not null and not atum_private.work_socket_valid(new.socket_path) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  return new;
end $$;
create trigger work_routes_socket_guard before insert or update of socket_path on atum_private.work_routes
  for each row execute function atum_private.work_socket_guard();

-- One row per Mac the edge may have to act on: a prepared Mac route (this environment) of an active device with a Work route
-- row, i.e. a Mac that has reported work_enroll or been provisioned. `qualifies` is the whole rule for owning a Work hostname:
-- the device is active with the terminal scope (the Mac route's own eligibility), it reported its socket path and the person
-- accepted the Work screen (D9), and the route is bound to the device's current native enrollment epoch (a key rotation withdraws
-- the Work block until the Mac enrolls again, and so withdraws the edge). The reported socket path must also be the gate's exact shape.
-- A row that does not qualify but whose edge state is 'dirty' is still returned: the provisioner removes its Work DNS record and ingress rule.
create function atum_private.work_edge_row(p_device uuid) returns jsonb language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('device',r.device,'owner',r.owner,'label',r.label,'tunnel_id',r.tunnel_id,'environment',r.environment,
    'host',atum_private.work_route_host(r.device),'socket_path',w.socket_path,'route_epoch',w.route_epoch,'audience_tag',w.audience_tag,
    'edge_state',w.edge_state,
    'qualifies',(d.state='active' and 'terminal'=any(d.scopes) and atum_private.work_socket_valid(w.socket_path) and w.grant_accepted_ms is not null
      and w.enrollment_epoch=d.enrollment_epoch),
    'lease_until',r.lease_until)
  from atum_private.mac_routes r
  join atum_private.device_services d on d.device_service_id=r.device
  join atum_private.work_routes w on w.device_service_id=r.device
  where r.device=p_device and r.state='prepared' and d.state='active'
$$;

create function atum.work_route_scan(p_env text) returns jsonb language plpgsql stable security definer
set search_path=pg_catalog,pg_temp as $$
begin
  if p_env is null or p_env !~ '^[a-z][a-z0-9-]{0,15}$' then raise exception 'matrix_invalid' using detail='invalid'; end if;
  return coalesce((select jsonb_agg(row order by row->>'device')
    from (select atum_private.work_edge_row(r.device) as row from atum_private.mac_routes r where r.environment=p_env and r.state='prepared') q
    where row is not null and ((row->>'qualifies')::boolean or row->>'edge_state'='dirty')),'[]'::jsonb);
end $$;

-- The claim: the same lock order as mac_route_cleanup_claim (the owner's advisory lock, then the route row). Null when the route is
-- not prepared, belongs to another environment, has no Work route row, or another writer holds a live lease. A claim renews the fence,
-- so a stale holder's later steps are refused.
create function atum.work_route_claim(p_device uuid,p_env text) returns jsonb language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
declare r atum_private.mac_routes; v_row jsonb;
begin
  if p_env is null or p_env !~ '^[a-z][a-z0-9-]{0,15}$' then raise exception 'matrix_invalid' using detail='invalid'; end if;
  select * into r from atum_private.mac_routes where device=p_device;
  if not found then return null; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||r.owner::text,0));
  select * into r from atum_private.mac_routes where device=p_device for update;
  if r.environment is distinct from p_env or r.state<>'prepared' or r.lease_until>clock_timestamp() then return null; end if;
  v_row:=atum_private.work_edge_row(p_device);
  if v_row is null then return null; end if;
  update atum_private.mac_routes set fence=gen_random_uuid(),lease_until=clock_timestamp()+interval '5 minutes',updated_at=clock_timestamp()
    where device=p_device returning * into r;
  return v_row||jsonb_build_object('fence',r.fence,'lease_until',r.lease_until);
end $$;

-- Renew (p_release false) or release (true) a claim. True only while the caller still holds it: the fence matches, the route is still
-- prepared and the lease has not lapsed. A lapsed or superseded claim answers false and changes nothing, so the provisioner stops
-- before any further Cloudflare write or tag. A release never changes the route's state (a withdrawal that arrived meanwhile stays).
create function atum.work_route_lease(p_device uuid,p_fence uuid,p_release boolean default false) returns boolean language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
declare r atum_private.mac_routes;
begin
  select * into r from atum_private.mac_routes where device=p_device;
  if not found then return false; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||r.owner::text,0));
  select * into r from atum_private.mac_routes where device=p_device for update;
  if r.fence is distinct from p_fence or r.lease_until<=clock_timestamp() then return false; end if;
  if p_release then
    update atum_private.mac_routes set lease_until=clock_timestamp(),updated_at=clock_timestamp() where device=p_device;
    return true;
  end if;
  if r.state<>'prepared' then return false; end if;
  update atum_private.mac_routes set lease_until=clock_timestamp()+interval '5 minutes',updated_at=clock_timestamp() where device=p_device;
  return true;
end $$;

-- Record that this Mac's Work resources may (p_state 'dirty') or no longer (p_state 'none') exist in Cloudflare. Same guard as the lease: the caller
-- must still hold the claim (fence matches, lease live), so a stale holder cannot clear the mark a newer run depends on. The provisioner marks
-- 'dirty' BEFORE its first ingress or DNS write and 'none' only after both are confirmed absent.
create function atum.work_route_edge_mark(p_device uuid,p_fence uuid,p_state text) returns boolean language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
declare r atum_private.mac_routes;
begin
  if p_state is null or p_state not in ('none','dirty') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  select * into r from atum_private.mac_routes where device=p_device;
  if not found then return false; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||r.owner::text,0));
  select * into r from atum_private.mac_routes where device=p_device for update;
  if r.fence is distinct from p_fence or r.lease_until<=clock_timestamp() or r.state<>'prepared' then return false; end if;
  update atum_private.work_routes set edge_state=p_state,updated_at=clock_timestamp() where device_service_id=p_device;
  return found;
end $$;

revoke all on function atum_private.work_edge_row(uuid),atum_private.work_socket_valid(text),atum_private.work_socket_guard()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.work_route_scan(text),atum.work_route_claim(uuid,text),atum.work_route_lease(uuid,uuid,boolean),atum.work_route_edge_mark(uuid,uuid,text)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.work_route_scan(text),atum.work_route_claim(uuid,text),atum.work_route_lease(uuid,uuid,boolean),atum.work_route_edge_mark(uuid,uuid,text) to service_role;
commit;
