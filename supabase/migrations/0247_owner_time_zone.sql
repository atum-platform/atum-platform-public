-- 0247: per-owner time zone for cloud routines (A38; owner 2026-10-19).
--
-- A cloud routine must run at the owner's local wall clock, and the owner travels. Clients report
-- their IANA zone on the native roster read (GET /api/matrix/v1/agents, header Atum-Time-Zone).
-- One value per owner, latest accepted report wins, no history and no per-device row: ordering is
-- commit order, so there is no changed_at column to keep. The report is best effort and never
-- fails the roster read; the Shell swallows every error and only acknowledges a stored value.
--
-- A changed value touches the owner's non-revoked cloud enrollments so 0159's
-- cloud_enrollment_change trigger advances change_id and the controller's next assignments poll
-- (<= 5 s) sees it. An unchanged report writes nothing and bumps nothing. An unknown zone is
-- ignored after validation against pg_timezone_names (only when it differs from the stored value).
--
-- The assignments feed is 0233's body verbatim plus exactly one jsonb pair; jsonb_strip_nulls
-- removes it for an unreported owner, so that assignment is byte-identical to 0233's output.
--
-- Erasure is explicit, never an FK cascade: the principal is retained as a tombstone. There is no
-- account-deletion function on this tree yet (spec/account-deletion/v1 says the routes and steps
-- are written but not deployed), so this migration provides the exact principals-keyed entry point
-- the future S10 eraser and its ops counterpart must call: atum.owner_time_zone_erase(uuid).
-- A legacy auth.users retirement cannot reach this row: atum.principals has no auth.users FK.
--
-- Depends on 0159 and 0233. Sits below the 0290 reserve, so the I1A lock migration_max stays 0290.
-- Rollback: supabase/rollbacks/0247_owner_time_zone.down.sql.
begin;

do $$ begin
  if to_regclass('atum_private.cloud_enrollments') is null then
    raise exception '0247 refused: 0159 (cloud execution authority) must be applied first';
  end if;
  if to_regprocedure('atum.cloud_controller_assignments(uuid,text,bigint)') is null then
    raise exception '0247 refused: 0233 (mobile agent lifecycle) must be applied first';
  end if;
end $$;

create table atum_private.owner_time_zones (
  owner uuid primary key references atum.principals(id),
  zone text not null check (length(zone) between 1 and 64)
);
alter table atum_private.owner_time_zones enable row level security;
revoke all on atum_private.owner_time_zones from public,anon,authenticated,service_role;

create function atum.owner_time_zone_report(p_owner uuid,p_zone text) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_stored text; v_changed integer;
begin
  if p_owner is null then raise exception 'matrix_invalid'; end if;
  if p_zone is null or length(p_zone) not between 1 and 64 then return false; end if;
  perform 1 from atum.principals p where p.id=p_owner;
  if not found then raise exception 'matrix_denied'; end if;
  select z.zone into v_stored from atum_private.owner_time_zones z where z.owner=p_owner;
  -- Same value: accepted, but no write and no change_id bump.
  if found and v_stored=p_zone then return true; end if;
  -- Only a different value costs a time-zone-name lookup; an unknown name is ignored.
  if not exists(select 1 from pg_catalog.pg_timezone_names t where t.name=p_zone) then return false; end if;
  -- Concurrent reports serialize on the owner primary key (the upsert waits on the other row); the later commit wins.
  insert into atum_private.owner_time_zones(owner,zone) values(p_owner,p_zone)
    on conflict (owner) do update set zone=excluded.zone
      where atum_private.owner_time_zones.zone is distinct from excluded.zone;
  get diagnostics v_changed=row_count;
  if v_changed>0 then
    -- 0159's trigger advances change_id on every update of a non-revoked enrollment.
    update atum_private.cloud_enrollments e set updated_at=clock_timestamp()
      where e.owner=p_owner and e.kind='cloud' and e.state<>'revoked';
  end if;
  return true;
end $$;

-- 0233:219-249 verbatim, plus exactly one jsonb pair.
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

-- Erasure does not touch enrollments: on account deletion the owner's enrollments are retired as well. Outside that
-- path a live controller would keep the previous zone until the owner's next enrollment change.
create function atum.owner_time_zone_erase(p_owner uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_owner is null then raise exception 'matrix_invalid'; end if;
  delete from atum_private.owner_time_zones z where z.owner=p_owner;
  return found;
end $$;

revoke all on function atum.owner_time_zone_report(uuid,text),atum.owner_time_zone_erase(uuid)
  from public,anon,authenticated;
grant execute on function atum.owner_time_zone_report(uuid,text),atum.owner_time_zone_erase(uuid)
  to service_role;

revoke all on function atum.cloud_controller_assignments(uuid,text,bigint)
  from public,anon,authenticated;
grant execute on function atum.cloud_controller_assignments(uuid,text,bigint) to service_role;

commit;
