-- 0333: coarse owner location for assistants (owner 2026-10-27, all-knowing warm-up L3).
--
-- The platform edge already knows a coarse city/region/country for an authenticated native request
-- (Vercel's x-vercel-ip-* headers). This stores ONE current value per owner, reported best effort
-- from the owner's own authenticated requests, and delivers it on the controller assignment beside
-- ownerTimeZone (0247). No coordinates, no IP address, no history and no per-device row: the same
-- coarse fact is all an assistant needs to say "around Ho Chi Minh City".
--
-- A report with the same value writes nothing and bumps nothing. A changed value touches the
-- owner's non-revoked cloud enrollments so 0159's trigger advances change_id and the controller's
-- next assignments poll (<= 5 s) sees it. Absent or malformed fields leave the stored row alone;
-- a report is accepted only when it carries at least one usable coarse fact. When the edge headers
-- are absent the Shell may report the already-stored IANA zone instead (source 'zone'), and the
-- city label is the zone's last segment with underscores read as spaces.
--
-- Privacy: owner-only, one switch (atum.owner_location_set_enabled). Turning it off clears the
-- coarse values immediately and makes every later report a no-op; the row remains so the choice
-- survives. Erasure is explicit, never an FK cascade: atum.owner_location_erase(uuid) is the
-- principals-keyed entry point the account eraser calls. The value is never returned by a
-- client-facing route except the owner's own Settings read, and never logged by the Shell.
--
-- Depends on 0159 and 0233. Assigned 0333 (coordinator allocation); 0331/0332 stay reserved for
-- in-flight lanes and 0328/0329 for the warm-up/company-board lanes. The I1A lock migration_max
-- moves to 0333 with this file.
-- Rollback: supabase/rollbacks/0333_owner_location.down.sql.
begin;

do $$ begin
  if to_regclass('atum_private.cloud_enrollments') is null then
    raise exception '0333 refused: 0159 (cloud execution authority) must be applied first';
  end if;
  if to_regprocedure('atum.cloud_controller_assignments(uuid,text,bigint)') is null then
    raise exception '0333 refused: 0233 (mobile agent lifecycle) must be applied first';
  end if;
end $$;

create table atum_private.owner_locations (
  owner uuid primary key references atum.principals(id),
  city text check (city is null or (length(city) between 1 and 96 and city !~ '[[:cntrl:]]')),
  region text check (region is null or (length(region) between 1 and 96 and region !~ '[[:cntrl:]]')),
  country text check (country is null or country ~ '^[A-Z]{2}$'),
  time_zone text check (time_zone is null or length(time_zone) between 1 and 64),
  source text not null check (source in ('edge','zone')),
  enabled boolean not null default true,
  updated_at timestamptz not null default clock_timestamp()
);
alter table atum_private.owner_locations enable row level security;
revoke all on atum_private.owner_locations from public,anon,authenticated,service_role;

-- One report of the caller's current coarse location. The source says where it came from:
-- 'edge' (the request's geo headers) or 'zone' (the owner's already-stored IANA zone, as a
-- city label only). A disabled owner accepts nothing and stores nothing.
create function atum.owner_location_report(
  p_owner uuid,
  p_city text,
  p_region text,
  p_country text,
  p_zone text,
  p_source text default 'edge'
) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  v_city text;
  v_region text;
  v_country text;
  v_zone text;
  v_source text;
  v_existing atum_private.owner_locations;
  v_changed integer;
begin
  if p_owner is null then raise exception 'matrix_invalid'; end if;
  if p_source is null or p_source not in ('edge','zone') then return false; end if;
  perform 1 from atum.principals p where p.id=p_owner;
  if not found then raise exception 'matrix_denied'; end if;

  -- Trim and bound every value here; the table checks are the last line, not the parser. A
  -- report is atomic: one malformed supplied field refuses the whole report and leaves the stored
  -- row exactly as it was, so a truncated header never half-updates a person's location.
  v_city := nullif(btrim(p_city), '');
  v_region := nullif(btrim(p_region), '');
  v_country := nullif(upper(btrim(p_country)), '');
  v_zone := nullif(btrim(p_zone), '');
  v_source := p_source;

  if v_city is not null and (length(v_city) > 96 or v_city ~ '[[:cntrl:]]') then return false; end if;
  if v_region is not null and (length(v_region) > 96 or v_region ~ '[[:cntrl:]]') then return false; end if;
  if v_country is not null and v_country !~ '^[A-Z]{2}$' then return false; end if;

  if v_source='zone' then
    if v_zone is null or length(v_zone) > 64
      or not exists(select 1 from pg_catalog.pg_timezone_names t where t.name=v_zone) then
      return false;
    end if;
    -- A zone's last segment, underscores read as spaces: "Asia/Ho_Chi_Minh" -> "Ho Chi Minh".
    v_city := coalesce(v_city, nullif(replace(regexp_replace(v_zone, '^.*/', ''), '_', ' '), ''));
    v_region := null;
    v_country := null;
  else
    -- An edge report always names a country; a city and region are optional. No country means
    -- no usable edge fact, so nothing is written.
    if v_country is null then return false; end if;
    -- The zone is auxiliary here: an unknown or malformed name is dropped, never a reason to
    -- lose the coarse facts.
    if v_zone is not null and (length(v_zone) > 64
      or not exists(select 1 from pg_catalog.pg_timezone_names t where t.name=v_zone)) then
      v_zone := null;
    end if;
  end if;

  select * into v_existing from atum_private.owner_locations l where l.owner=p_owner;
  -- A disabled owner stores nothing; the report is simply not accepted.
  if found and not v_existing.enabled then return false; end if;
  -- Same value: accepted, but no write and no change_id bump.
  if found and v_existing.city is not distinct from v_city
    and v_existing.region is not distinct from v_region
    and v_existing.country is not distinct from v_country
    and v_existing.time_zone is not distinct from v_zone
    and v_existing.source is not distinct from v_source then
    return true;
  end if;

  -- Concurrent reports serialize on the owner primary key (the upsert waits on the other row); the
  -- later commit wins. A disabled row is never overwritten by a report.
  insert into atum_private.owner_locations(owner,city,region,country,time_zone,source,enabled)
    values(p_owner,v_city,v_region,v_country,v_zone,v_source,true)
    on conflict (owner) do update set
      city=excluded.city,region=excluded.region,country=excluded.country,time_zone=excluded.time_zone,
      source=excluded.source,updated_at=clock_timestamp()
      where atum_private.owner_locations.enabled
        and (atum_private.owner_locations.city is distinct from excluded.city
          or atum_private.owner_locations.region is distinct from excluded.region
          or atum_private.owner_locations.country is distinct from excluded.country
          or atum_private.owner_locations.time_zone is distinct from excluded.time_zone
          or atum_private.owner_locations.source is distinct from excluded.source);
  get diagnostics v_changed=row_count;
  if v_changed>0 then
    -- 0159's trigger advances change_id on every update of a non-revoked enrollment.
    update atum_private.cloud_enrollments e set updated_at=clock_timestamp()
      where e.owner=p_owner and e.kind='cloud' and e.state<>'revoked';
  end if;
  return v_changed>0;
end $$;

-- The owner's own Settings view. No row is the default: on, with no coarse value yet.
create function atum.owner_location_read(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v atum_private.owner_locations;
begin
  if p_owner is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals p where p.id=p_owner;
  if not found then raise exception 'matrix_denied'; end if;
  select * into v from atum_private.owner_locations l where l.owner=p_owner;
  if not found then return jsonb_build_object('enabled',true); end if;
  return jsonb_strip_nulls(jsonb_build_object(
    'enabled',v.enabled,
    'city',case when v.enabled then v.city end,
    'region',case when v.enabled then v.region end,
    'country',case when v.enabled then v.country end));
end $$;

-- Off clears the coarse values immediately (privacy), keeping the row so the choice survives. Off
-- must also be durable when no row exists yet (a fresh owner, or a row the account eraser deleted):
-- the upsert stores a disabled, valueless row, so the next read cannot fall back to the default-on
-- view and the next report stays a no-op. On stores no location by itself: the next authenticated
-- request reports it again.
create function atum.owner_location_set_enabled(p_owner uuid, p_enabled boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_changed integer;
begin
  if p_owner is null or p_enabled is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals p where p.id=p_owner;
  if not found then raise exception 'matrix_denied'; end if;
  if p_enabled then
    insert into atum_private.owner_locations(owner,source,enabled)
      values(p_owner,'edge',true)
      on conflict (owner) do update set enabled=true,updated_at=clock_timestamp()
        where not atum_private.owner_locations.enabled;
  else
    -- An UPDATE alone would no-op with no row (fresh owner, erased row) and the read would keep
    -- reporting the default on, so the next roster read would re-report a city. The upsert makes
    -- the off choice durable; a repeated off changes nothing and bumps nothing.
    insert into atum_private.owner_locations(owner,source,enabled)
      values(p_owner,'edge',false)
      on conflict (owner) do update set enabled=false,city=null,region=null,country=null,
        time_zone=null,updated_at=clock_timestamp()
        where atum_private.owner_locations.enabled
          or coalesce(atum_private.owner_locations.city,atum_private.owner_locations.region,
               atum_private.owner_locations.country,atum_private.owner_locations.time_zone) is not null;
  end if;
  get diagnostics v_changed=row_count;
  if v_changed>0 then
    update atum_private.cloud_enrollments e set updated_at=clock_timestamp()
      where e.owner=p_owner and e.kind='cloud' and e.state<>'revoked';
  end if;
  return atum.owner_location_read(p_owner);
end $$;

-- 0247's assignments body verbatim, plus exactly one jsonb pair: a nested ownerLocation object with
-- only the non-null coarse fields, and only while the owner has the feature enabled. An owner with
-- no row, a disabled row, or a row with no coarse value keeps an assignment byte-identical to 0247.
create or replace function atum.cloud_controller_assignments(
  p_controller uuid,p_credential_digest text,p_after bigint default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
  if p_after is not null and p_after<0 then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(item order by change_id),'[]'::jsonb) into result from (
    select e.change_id,jsonb_strip_nulls(jsonb_build_object(
      'changeId',e.change_id,'executorId',e.executor,'enrollmentId',e.id,
      'kind',e.kind,'ownerPrincipal',e.owner,'_ownerIssuer',coalesce(b.issuer,m.issuer),
      '_ownerMasUser',coalesce(b.subject,oi.subject),'agentPrincipal',e.agent,
      'agentUserId',m.matrix_user,'deviceId',x.device,'enrollmentState',e.state,
      'trust',e.trust,'disclosureVersion',e.disclosure_version,
      'ownerDevice',e.owner_device,'conversationBootstrap',
        case when lifecycle.request is not null and lifecycle.room_id is null then true end,
      'ownerTimeZone',(select z.zone from atum_private.owner_time_zones z where z.owner=e.owner),
      'ownerLocation',(select case when l.enabled and coalesce(l.city,l.region,l.country) is not null
          then jsonb_strip_nulls(jsonb_build_object('city',l.city,'region',l.region,'country',l.country))
        end from atum_private.owner_locations l where l.owner=e.owner),
      'handoffUntil',case when e.handoff_until is null then null
        else floor(extract(epoch from e.handoff_until)*1000) end)) item
    from atum_private.cloud_enrollments e join atum.matrix_executors x on x.id=e.executor
      left join atum.matrix_agents m on m.principal=e.agent and m.owner=e.owner
      left join atum_private.cloud_owner_reader_bindings b on b.enrollment=e.id
      left join atum.principal_identities oi on oi.principal=e.owner and oi.issuer=m.issuer
      left join atum_private.mobile_agent_lifecycle_requests lifecycle on lifecycle.enrollment=e.id
    where e.controller=p_controller and (p_after is null or e.change_id>p_after)
      and (e.state<>'revoked' or e.updated_at>clock_timestamp()-interval '24 hours')
    order by e.change_id limit 100
  ) rows;
  return jsonb_build_object('assignments',result,
    'cursor','c'||coalesce((result->-1->>'changeId')::bigint,p_after,0),'pollAfterMs',5000);
end $$;

create function atum.owner_location_erase(p_owner uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_owner is null then raise exception 'matrix_invalid'; end if;
  delete from atum_private.owner_locations l where l.owner=p_owner;
  return found;
end $$;

revoke all on function atum.owner_location_report(uuid,text,text,text,text,text),
  atum.owner_location_read(uuid),atum.owner_location_set_enabled(uuid,boolean),
  atum.owner_location_erase(uuid)
  from public,anon,authenticated;
grant execute on function atum.owner_location_report(uuid,text,text,text,text,text),
  atum.owner_location_read(uuid),atum.owner_location_set_enabled(uuid,boolean),
  atum.owner_location_erase(uuid)
  to service_role;

revoke all on function atum.cloud_controller_assignments(uuid,text,bigint)
  from public,anon,authenticated;
grant execute on function atum.cloud_controller_assignments(uuid,text,bigint) to service_role;

commit;
