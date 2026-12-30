-- 0330: the controller's conversation bind also records the canonical room for agents
-- that predate 0312 or were never bound through the phone lifecycle.
--
-- Evidence (production, 2026-10-27).  The built-in follow-up sweep always deferred with
-- `home_unavailable` for the owner's cloud agents: migration 0316's claim reads
-- atum_private.canonical_rooms(owner,agent), and production held only app rows there.  Those
-- agents have live `cloud` enrollments and active cloud home placements but no
-- mobile_agent_lifecycle_requests row, so 0312's bind (which required one) could never record
-- them, and the desktop/controller already resolves their direct owner-and-agent room locally.
--
-- The rule.  `atum.cloud_controller_agent_lifecycle_room` is the controller-authenticated bind
-- for the room it validated as this owner-and-agent pair's direct conversation.  It keeps 0312's
-- canonical recording exactly; the only change is that a live `cloud` enrollment for the exact
-- executor, controller, owner and agent is sufficient when there is no lifecycle row (the row is
-- still bound and conflict-checked when it exists).  No caller can name an owner or agent: both
-- come from the enrollment.  An existing canonical mapping is never replaced (moves stay deferred).
-- The Shell route verifies through Synapse that the room holds exactly this owner and agent before
-- calling this function, so a group or foreign room never reaches the record step.
--
-- Repair.  The platform's only authoritative record of an agent's direct room is
-- mobile_agent_lifecycle_requests.room_id; 0312's atum_private.canonical_agent_rooms_from_lifecycle()
-- already backfills from it and remains the one-shot helper to run.  Agents with no such row (the
-- production case above) are covered by this bind, not by a backfill.
--
-- Guard.  Replaces ONE body, production's exactly:
-- atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text), md5
-- f4f534c01101003edda9336912dfc81f (0312's text).  It refuses on any other body, so a second apply
-- refuses too, and it checks the new body's md5 before it commits.
-- Depends on 0233, 0244 and 0312.
-- Rollback: supabase/rollbacks/0330_canonical_agent_room_bind.down.sql (restores 0312's body;
-- recorded rows stay).
begin;
set local lock_timeout = '5s';

do $guard$
begin
  if to_regclass('atum_private.cloud_enrollments') is null
    or to_regclass('atum_private.mobile_agent_lifecycle_requests') is null
    or to_regclass('atum_private.canonical_rooms') is null
    or to_regprocedure('atum_private.canonical_room_record(uuid,uuid,uuid,text)') is null
    or to_regprocedure('atum_private.canonical_room_fits(text)') is null then
    raise exception '0330 refused: 0233, 0244 and 0312 must be applied first';
  end if;
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text)')))
      is distinct from 'f4f534c01101003edda9336912dfc81f' then
    raise exception '0330 refused: atum.cloud_controller_agent_lifecycle_room is not the reviewed 0312 body';
  end if;
end $guard$;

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
  -- The row exists only for the phone/sign-up lifecycle.  An existing binding is never replaced;
  -- a roomless row is bound here exactly as in 0233/0312 so its bootstrap bit clears.
  if found then
    if v_row.room_id is not null and v_row.room_id<>p_room
      then raise exception 'matrix_conflict' using errcode='PT409'; end if;
    if v_row.room_id is null then
      update atum_private.mobile_agent_lifecycle_requests set room_id=p_room,
        updated_at=clock_timestamp() where owner=v_row.owner and request=v_row.request;
      -- Assignment polling must observe that conversationBootstrap changed to false.
      update atum_private.cloud_enrollments set updated_at=clock_timestamp()
        where id=v_enrollment.id;
    end if;
  end if;
  -- 0312: the room just bound (or bound earlier and not yet recorded) is the agent's canonical
  -- room, for `GET /agents` `roomId` and the follow-up sweep claim.  An existing mapping is never
  -- replaced; a failure here never fails the binding.
  if atum_private.canonical_room_fits(p_room)
    and not exists(select 1 from atum_private.canonical_rooms r
      where r.owner=v_enrollment.owner and r.agent=v_enrollment.agent) then
    begin
      perform atum_private.canonical_room_record(v_enrollment.owner,null,v_enrollment.agent,p_room);
    exception when others then
      null;
    end;
  end if;
  return jsonb_build_object('profile','atum.controller-agent-lifecycle/1','roomId',p_room);
end $$;

do $check$
begin
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text)')))
      is distinct from '4cf64343afdb7512c502f97fca911f50' then
    raise exception '0330 failed: the installed body is not the reviewed one';
  end if;
end $check$;

commit;
