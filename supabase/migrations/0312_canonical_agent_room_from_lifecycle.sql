-- 0312: `GET /agents` `roomId` is the agent's room once the platform has bound it.
--
-- Evidence (atum-app walkthrough r3, G7, and read-only production counts, 2026-10-25).  A cloud assistant's room exists, the
-- owner joined it, the platform even holds it (atum_private.mobile_agent_lifecycle_requests.room_id, bound by the controller
-- through atum.cloud_controller_agent_lifecycle_room: 0233 for a phone-created assistant, 0246 gives the sign-up default the
-- same row), and `GET /agents` still reported `roomId: null`.  The roster reads atum_private.canonical_rooms (0244, Contract 5),
-- "the recorded canonical room or explicit null", and 0244 deliberately shipped the record mechanism with no caller: "who records
-- or moves a mapping ... remain deferred".  Production had 0 agent rows there (3 app rows, written by 0287).  So `roomId` was
-- null for every agent, always.
--
-- The rule.  The one place the platform learns an agent's room with authority is the controller's binding of the room it just
-- made.  That is the record point: after the binding (and on a replay of it, so a bound-but-unrecorded row heals) the same room
-- becomes the agent's canonical room, unless a mapping is already recorded (never replaced here: moves stay deferred) or the
-- room does not fit the canonical grammar (the lifecycle table's own check is looser).  Recording is presentation, not authority:
-- a failure to record never fails the binding.  Nothing is discovered or guessed: an agent whose room the platform never bound
-- (a Mac-first assistant) keeps `roomId: null`, which is exactly what the contract says null means.
--
-- Backfill.  The same rule applied once to rows bound before this migration, through
-- atum_private.canonical_agent_rooms_from_lifecycle() (kept so a test, or an operator, can run it again; service_role only).
--
-- Guard.  Replaces ONE body, production's exactly: atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text), md5
-- 3e2cd2e968dd60fd5be55efe3783c718 (0233's text, read from production on 2026-10-25).  It refuses on any other body, so a second
-- apply refuses too, and it checks the new body's md5 (f4f534c01101003edda9336912dfc81f) before it commits.  A later lane that changes the function rebases this
-- migration onto its body.  Depends on 0233 and 0244.
-- Rollback: supabase/rollbacks/0312_canonical_agent_room_from_lifecycle.down.sql (restores 0233's body; recorded rows stay).
begin;
set local lock_timeout = '5s';

do $guard$
begin
  if to_regclass('atum_private.mobile_agent_lifecycle_requests') is null
    or to_regclass('atum_private.canonical_rooms') is null
    or to_regprocedure('atum_private.canonical_room_record(uuid,uuid,uuid,text)') is null then
    raise exception '0312 refused: 0233 (mobile agent lifecycle) and 0244 (canonical room lookup) must be applied first';
  end if;
  -- A missing function reads as null, which is distinct from every md5, so it refuses too.
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text)')))
      is distinct from '3e2cd2e968dd60fd5be55efe3783c718' then
    raise exception '0312 refused: atum.cloud_controller_agent_lifecycle_room is not the reviewed 0233 body';
  end if;
end $guard$;

-- Whether a room is one Contract 5 accepts (a server-qualified room ID, 4..1,024 bytes).
create function atum_private.canonical_room_fits(p_room text) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_room is not null and octet_length(p_room) between 4 and 1024 and p_room ~ '^![!-9;-~]+:[!-~]+$';
$$;

-- Backfill and re-run: every active assistant's bound lifecycle room that fits and has no mapping yet.
create function atum_private.canonical_agent_rooms_from_lifecycle() returns integer
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_count integer;
begin
  with recorded as (
    insert into atum_private.canonical_rooms(owner,agent,room_id)
    select l.owner,l.agent,l.room_id
    from atum_private.mobile_agent_lifecycle_requests l
      join atum.assistants a on a.id=l.assistant and a.status='active'
      join atum.matrix_agents m on m.principal=l.agent and m.owner=l.owner and m.app_id is null
      join atum.principals o on o.id=l.owner and o.kind='human' and o.state='active'
    where l.agent is not null and l.room_id is not null and atum_private.canonical_room_fits(l.room_id)
    on conflict (owner,agent) where agent is not null do nothing
    returning 1)
  select count(*) into v_count from recorded;
  return v_count;
end $$;

revoke all on function atum_private.canonical_room_fits(text),atum_private.canonical_agent_rooms_from_lifecycle()
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum_private.canonical_agent_rooms_from_lifecycle() to service_role;

-- 0233's body, plus the record step marked 0312.
create or replace function atum.cloud_controller_agent_lifecycle_room(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_room text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_enrollment atum_private.cloud_enrollments;
  v_row atum_private.mobile_agent_lifecycle_requests;
begin
  if p_room is null or length(p_room) not between 2 and 1024 or p_room !~ '^![!-~]+$'
    then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.mobile-agent-lifecycle-executor:'||p_executor::text,232));
  select * into v_enrollment from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller and kind='cloud'
      and state not in ('revoking','revoked') for share;
  if not found then raise exception 'matrix_denied'; end if;
  select lifecycle.* into v_row from atum_private.mobile_agent_lifecycle_requests lifecycle
    where lifecycle.enrollment=v_enrollment.id and lifecycle.owner=v_enrollment.owner
      and lifecycle.agent=v_enrollment.agent for update;
  if not found then raise exception 'matrix_denied'; end if;
  if v_row.room_id is not null and v_row.room_id<>p_room
    then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  if v_row.room_id is null then
    update atum_private.mobile_agent_lifecycle_requests set room_id=p_room,
      updated_at=clock_timestamp() where owner=v_row.owner and request=v_row.request;
    -- Assignment polling must observe that conversationBootstrap changed to false.
    update atum_private.cloud_enrollments set updated_at=clock_timestamp()
      where id=v_enrollment.id;
  end if;
  -- 0312: the room just bound (or bound earlier and not yet recorded) is the agent's canonical room, for `GET /agents` `roomId`.
  -- An existing mapping is never replaced; a failure here never fails the binding.
  if atum_private.canonical_room_fits(p_room)
    and not exists(select 1 from atum_private.canonical_rooms r where r.owner=v_row.owner and r.agent=v_row.agent) then
    begin
      perform atum_private.canonical_room_record(v_row.owner,null,v_row.agent,p_room);
    exception when others then
      null;
    end;
  end if;
  return jsonb_build_object('profile','atum.controller-agent-lifecycle/1','roomId',p_room);
end $$;

select atum_private.canonical_agent_rooms_from_lifecycle();

do $check$
begin
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text)')))
      is distinct from 'f4f534c01101003edda9336912dfc81f' then
    raise exception '0312 failed: the installed body is not the reviewed one';
  end if;
end $check$;

commit;
